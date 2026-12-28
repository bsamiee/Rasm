#include "padding.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <optional>
#include <ranges>
#include <utility>
#include <vector>

#include "domain.h"
#include "graphics/imaging/filters/distance_transform.h"
#include "graphics/imaging/filters/distance_transform.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/textures.h"
#include "outlines.h"

using graphics::imaging::Nearest_sites;
using graphics::scheduling::buffer;
using graphics::scheduling::Plan;
using graphics::scheduling::plane;
using graphics::scheduling::Record;
using graphics::scheduling::Resource;
using graphics::scheduling::stated;
using graphics::scheduling::within;

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Kernels {
    const char* nearest;
    const char* continued;
};

struct Seam_side {
    Resource mask;
    Resource sites;
    std::array<Resource, relief_planes> planes;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ARGUMENTS]

auto bound(scheduling_argument_kind kind, std::uint32_t slot, Resource resource, scheduling_access access = scheduling_access_read) -> scheduling_argument {
    return {.kind = kind, .slot = slot, .resource = std::to_underlying(resource), .access = access};
}

auto textures(std::uint32_t first, const std::array<Resource, relief_planes>& planes, scheduling_access access = scheduling_access_read) -> std::vector<scheduling_argument> {
    const auto placed = [&](const auto& entry) {
        const auto& [index, resource] = entry;
        return bound(scheduling_argument_kind_texture, first + static_cast<std::uint32_t>(index), resource, access);
    };
    return std::views::enumerate(planes) | std::views::transform(placed) | std::ranges::to<std::vector>();
}

// --- [REFUSALS]

auto laid_out(const imaging_padding& asked, const scheduling_request& request) -> scheduling_resource {
    return plane(scheduling_format_any, asked.width > 0U ? asked.width : request.width, asked.height > 0U ? asked.height : request.height);
}

constexpr auto reads_scale(imaging_turn turn) -> bool {
    switch (turn) {
    case imaging_turn_none:
    case imaging_turn_kept:
    case imaging_turn_name:
        return false;
    case imaging_turn_vector_down:
    case imaging_turn_vector_up:
    case imaging_turn_moment:
    case imaging_turn_axis:
        return true;
    }
}

auto accepted(const imaging_padding& asked, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    constexpr double longest = relief_side - 1U;
    const auto whole = laid_out(asked, request);
    const auto scaled = [](const std::expected<void, scheduling_refusal>& held, const auto& entry) static {
        const auto& [index, lane] = entry;
        const double scale = reads_scale(lane.turn) ? std::abs(double{lane.scale}) : 1.0;
        return !held ? held : within("lanes.scale", scale, double{std::numeric_limits<float>::min()}, double{std::numeric_limits<float>::max()}, static_cast<std::uint32_t>(index) + 1U);
    };
    return within("width", whole.extent[0], std::max(request.width, 1U), longest)
        .and_then([&] { return within("height", whole.extent[1], std::max(request.height, 1U), longest); })
        .and_then([&] { return within("first.x", asked.first.x, 0.0, whole.extent[0] - request.width); })
        .and_then([&] { return within("first.y", asked.first.y, 0.0, whole.extent[1] - request.height); })
        .and_then([&] { return within("channel", asked.channel, 0.0, 3.0); })
        .and_then([&] { return within("reach", asked.reach, 0.0, relief_side); })
        .and_then([&] { return std::ranges::fold_left(std::views::enumerate(asked.lanes), std::expected<void, scheduling_refusal>{}, scaled); });
}

// --- [PASSES]

constexpr auto kernels_for(imaging_padding_numbers numbers) -> Kernels {
    switch (numbers) {
    case imaging_padding_numbers_real:
        return {.nearest = "chart_padding", .continued = "imaging_chart_continuation"};
    case imaging_padding_numbers_signed:
        return {.nearest = "chart_padding_integer", .continued = "imaging_chart_continuation_integer"};
    case imaging_padding_numbers_unsigned:
        return {.nearest = "chart_padding_counts", .continued = "imaging_chart_continuation_counts"};
    }
}

auto kept_channels(const imaging_padding& asked) -> std::uint32_t {
    return std::ranges::fold_left(std::views::enumerate(asked.lanes), 0U, [](std::uint32_t held, const auto& entry) static {
        const auto& [channel, lane] = entry;
        return held | static_cast<std::uint32_t>(lane.turn == imaging_turn_kept) << static_cast<std::uint32_t>(channel);
    });
}

auto padded(const imaging_padding& asked, const scheduling_request& request) -> Plan {
    Plan plan{request, imaging_padding_role_padded};
    const auto whole = laid_out(asked, request);
    const auto kernels = kernels_for(asked.numbers);
    const auto each_plane = [](auto held) static {
        std::array<Resource, relief_planes> planes{};
        std::ranges::transform(std::views::indices(std::uint32_t{relief_planes}), planes.begin(), held);
        return planes;
    };
    const auto wanted = [&](std::uint32_t index) { return plan.wants(imaging_padding_role_padded + index); };
    const auto side = [&](imaging_padding_role mask, imaging_padding_role first) {
        const imaging_distance_transform covered{
            .threshold = asked.threshold, .first = 1U << asked.channel, .across = metal_wrap_mode_code_clamp, .down = metal_wrap_mode_code_clamp, .texel_size = {.x = 1.0F, .y = 1.0F}
        };
        const auto marked = plan.required(mask, whole);
        return Seam_side{.mask = marked, .sites = Nearest_sites::of(plan, covered, marked, whole.extent[0], whole.extent[1]).storage, .planes = each_plane([&](std::uint32_t index) {
                             return wanted(index) || index == 0U ? plan.required(first + index, whole) : Resource::none;
                         })};
    };
    const auto here = side(imaging_padding_role_mask, imaging_padding_role_planes);
    const auto outputs =
        each_plane([&](std::uint32_t index) { return wanted(index) ? plan.result(imaging_padding_role_padded + index, plane(scheduling_format_any, request.width, request.height)) : Resource::none; });

    // --- [NEAREST]

    const Chart_padding settings{.first = asked.first, .squared_radius = asked.reach * asked.reach, .kept = kept_channels(asked)};
    plan.add({.function = kernels.nearest, .grid = {request.width, request.height, 1U}, .cut = scheduling_axis_flags_all},
        std::views::concat(textures(0U, outputs, scheduling_access_written), textures(relief_planes, here.planes), std::views::single(bound(scheduling_argument_kind_buffer, 0U, here.sites)))
            | std::ranges::to<std::vector>(),
        {.records = {Record{settings}}});

    // --- [CONTINUATIONS]

    const auto continue_charts = [&](std::uint32_t count) {
        const bool leaves = plan.holds(imaging_padding_role_far_mask);
        const auto there = leaves ? side(imaging_padding_role_far_mask, imaging_padding_role_far_planes) : here;
        const auto rows = plan.required(imaging_padding_role_continuations, buffer(count * sizeof(imaging_continuation)));
        imaging_carried_planes carried{
            .source = asked.corner,
            .output = {.x = asked.corner.x + asked.first.x, .y = asked.corner.y + asked.first.y},
            .beyond = leaves ? asked.beyond : packed_float2{.x = static_cast<float>(asked.corner.x), .y = static_cast<float>(asked.corner.y)},
            .coverage = asked.channel
        };
        std::ranges::copy(asked.lanes, std::ranges::begin(carried.lanes));
        plan.add({.function = kernels.continued, .grid = {count, 1U, 1U}, .cut = scheduling_axis_flags_x},
            std::views::concat(textures(0U, outputs, scheduling_access_updated),
                textures(relief_planes, here.planes),
                textures(2U * relief_planes + 1U, there.planes),
                std::array{
                    bound(scheduling_argument_kind_texture, 2U * relief_planes, here.mask),
                    bound(scheduling_argument_kind_buffer, 0U, here.sites),
                    bound(scheduling_argument_kind_buffer, 2U, rows),
                    bound(scheduling_argument_kind_buffer, 3U, there.sites)
                })
                | std::ranges::to<std::vector>(),
            {.records = {Record{carried}}});
    };
    std::ranges::for_each(asked.continuations > 0U ? std::optional{asked.continuations} : std::nullopt, continue_charts);
    return plan;
}

}

// --- [EXPORTS] -------------------------------------------------------------------------

extern "C" auto imaging_padding_plan(const imaging_padding* padding, const scheduling_request* request, void* _Nullable storage, std::size_t size, scheduling_refusal* _Nullable refusal) noexcept
    -> std::size_t {
    return stated([&] { return accepted(*padding, *request).transform([&] { return padded(*padding, *request); }); }, storage, size, refusal);
}
