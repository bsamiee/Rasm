#include "padding.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <optional>
#include <ranges>
#include <vector>

#include "domain.h"
#include "graphics/imaging/filters/distance_transform.h"
#include "graphics/imaging/filters/distance_transform.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/textures.h"

using graphics::imaging::Nearest_sites;
using graphics::scheduling::buffer;
using graphics::scheduling::each_row;
using graphics::scheduling::every;
using graphics::scheduling::greatest_finite;
using graphics::scheduling::least_normal;
using graphics::scheduling::Plan;
using graphics::scheduling::plane;
using graphics::scheduling::Record;
using graphics::scheduling::Resource;
using graphics::scheduling::stated;
using graphics::scheduling::storage;
using graphics::scheduling::texture;
using graphics::scheduling::within;
using graphics::scheduling::within_limits;

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Tile_side {
    Resource sites;
    std::vector<Resource> planes;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ARGUMENTS]

auto textures(std::uint32_t first, const std::vector<Resource>& planes, scheduling_access access = scheduling_access_read) {
    return std::views::enumerate(planes) | std::views::transform([=](const auto& entry) {
        const auto& [index, resource] = entry;
        return texture(first + static_cast<std::uint32_t>(index), resource, access);
    }) | std::ranges::to<std::vector>();
}

// --- [REFUSALS]

auto laid_out(const imaging_padding& asked, const scheduling_request& request) -> scheduling_resource {
    return plane(scheduling_format_any, asked.width > 0U ? asked.width : request.width, asked.height > 0U ? asked.height : request.height);
}

auto accepted(const imaging_padding& asked, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    constexpr double longest = relief_side - 1U;
    const auto whole = laid_out(asked, request);
    const auto scaled = [](const imaging_carried_lane& lane, std::uint32_t row) static {
        return within("lanes.scale", lane.turn < imaging_turn_vector_down ? 1.0 : std::abs(double{lane.scale}), least_normal, greatest_finite, row);
    };
    return every(within("width", whole.extent[0], std::max(request.width, 1U), longest),
        within("height", whole.extent[1], std::max(request.height, 1U), longest),
        within("first.x", asked.first.x, 0.0, static_cast<double>(whole.extent[0]) - request.width),
        within("first.y", asked.first.y, 0.0, static_cast<double>(whole.extent[1]) - request.height),
        within_limits(asked, asked.channel, asked.reach),
        each_row(asked.lanes, scaled));
}

// --- [PASSES]

auto padded(const imaging_padding& asked, const scheduling_request& request) -> Plan {
    Plan plan{request, imaging_padding_role_padded};
    const auto whole = laid_out(asked, request);
    constexpr std::array nearest{"chart_padding", "chart_padding_integer", "chart_padding_counts"};
    constexpr std::array continued{"imaging_chart_continuation", "imaging_chart_continuation_integer", "imaging_chart_continuation_counts"};
    const auto each_plane = [](auto held) static { return std::views::indices(std::uint32_t{relief_planes}) | std::views::transform(held) | std::ranges::to<std::vector>(); };
    const auto wanted = [&](std::uint32_t index) { return plan.wants(imaging_padding_role_padded + index); };
    const imaging_distance_transform covered{
        .threshold = asked.threshold, .first = 1U << asked.channel, .across = metal_wrap_mode_code_clamp, .down = metal_wrap_mode_code_clamp, .texel_size = {1.0F, 1.0F}
    };
    const auto side = [&](Resource mask, imaging_padding_role first) {
        const auto held = [&](std::uint32_t index) { return wanted(index) || index == 0U ? plan.required(first + index, whole) : Resource::none; };
        return Tile_side{.sites = Nearest_sites::of(plan, covered, mask, whole.extent[0], whole.extent[1]).storage, .planes = each_plane(held)};
    };
    const auto mask = plan.required(imaging_padding_role_mask, whole);
    const auto here = side(mask, imaging_padding_role_planes);
    const auto outputs = each_plane([&](std::uint32_t index) { return wanted(index) ? plan.result(imaging_padding_role_padded + index, plan.picture(scheduling_format_any)) : Resource::none; });

    // --- [NEAREST]

    plan.add({.function = nearest.at(asked.numbers), .grid = {request.width, request.height, 1U}, .cut = scheduling_axis_flags_all},
        std::views::concat(textures(0U, outputs, scheduling_access_written), textures(relief_planes, here.planes), std::views::single(storage(0U, here.sites))) | std::ranges::to<std::vector>(),
        {.records = {Record{asked}}});

    // --- [CONTINUATIONS]

    const auto continue_charts = [&](std::uint32_t count) {
        const bool leaves = plan.holds(imaging_padding_role_far_mask);
        const auto there = leaves ? side(plan.required(imaging_padding_role_far_mask, whole), imaging_padding_role_far_planes) : here;
        const auto rows = plan.required(imaging_padding_role_continuations, buffer(count * sizeof(imaging_continuation)));
        auto carried = asked;
        carried.beyond = leaves ? asked.beyond : packed_float2{static_cast<float>(asked.corner.x), static_cast<float>(asked.corner.y)};
        plan.add({.function = continued.at(asked.numbers), .grid = {count, 1U, 1U}, .cut = scheduling_axis_flags_x},
            std::views::concat(textures(0U, outputs, scheduling_access_updated),
                textures(relief_planes, here.planes),
                textures(2U * relief_planes + 1U, there.planes),
                std::array{texture(2U * relief_planes, mask), storage(0U, here.sites), storage(2U, rows), storage(3U, there.sites)})
                | std::ranges::to<std::vector>(),
            {.records = {Record{carried}}});
    };
    std::ranges::for_each(asked.continuations > 0U ? std::optional{asked.continuations} : std::nullopt, continue_charts);
    return plan;
}

}

// --- [INTERFACE]

extern "C" auto imaging_padding_plan(const imaging_padding* padding, const scheduling_request* request, void* _Nullable room, std::size_t size, scheduling_refusal* _Nullable refusal) noexcept
    -> std::size_t {
    return stated([&] { return accepted(*padding, *request).transform([&] { return padded(*padding, *request); }); }, room, size, refusal);
}
