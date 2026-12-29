#include "padding.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/parameters/vectors.h"
#include "domain.h"
#include "graphics/imaging/filters/distance_transform.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"

using graphics::imaging::Nearest_sites;
using graphics::imaging::texels_above;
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
    std::array<Resource, imaging_relief_planes> planes;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [REFUSALS]

auto laid_out(const imaging_padding& asked, const scheduling_request& request) -> scheduling_resource {
    return plane(scheduling_format_any, asked.width > 0U ? asked.width : request.width, asked.height > 0U ? asked.height : request.height);
}

auto accepted(const imaging_padding& asked, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    constexpr double longest = imaging_relief_side - 1U;
    const auto whole = laid_out(asked, request);
    const auto scaled = [](const imaging_carried_lane& lane, std::uint32_t row) static {
        return within("lanes.scale", lane.turn < imaging_turn_vector_down ? 1.0 : std::abs(double{lane.scale}), least_normal, greatest_finite, row);
    };
    return every(within("width", whole.extent[0], std::max(request.width, 1U), longest),
        within("height", whole.extent[1], std::max(request.height, 1U), longest),
        within("first.x", asked.first.x, 0.0, static_cast<double>(whole.extent[0]) - request.width),
        within("first.y", asked.first.y, 0.0, static_cast<double>(whole.extent[1]) - request.height),
        within_limits(asked, asked.channel, asked.reach),
        within("numbers", asked.numbers, imaging_padding_numbers_real, imaging_padding_numbers_unsigned),
        each_row(asked.lanes, scaled));
}

// --- [PASSES]

auto padded(const imaging_padding& asked, const scheduling_request& request) -> Plan {
    Plan plan{request, imaging_padding_role_padded};
    const auto whole = laid_out(asked, request);
    const auto [nearest, continued] = [&] {
        switch (asked.numbers) {
        case imaging_padding_numbers_real:
            return std::array{"chart_padding", "imaging_chart_continuation"};
        case imaging_padding_numbers_signed:
            return std::array{"chart_padding_integer", "imaging_chart_continuation_integer"};
        case imaging_padding_numbers_unsigned:
            return std::array{"chart_padding_counts", "imaging_chart_continuation_counts"};
        }
        __builtin_verbose_trap("imaging", "Unknown padding component type");
    }();
    const auto each_plane = [](auto held) static {
        return [&]<std::uint32_t... Plane>(std::integer_sequence<std::uint32_t, Plane...>) { return std::array{held(Plane)...}; }(std::make_integer_sequence<std::uint32_t, imaging_relief_planes>{});
    };
    const auto wanted = [&](std::uint32_t index) { return plan.wants(imaging_padding_role_padded + index); };
    const auto covered = texels_above(asked.channel, asked.threshold);
    const auto side = [&](Resource mask, imaging_padding_role first) {
        const auto held = [&](std::uint32_t index) { return wanted(index) || index == 0U ? plan.required(first + index, whole) : Resource::none; };
        return Tile_side{.sites = Nearest_sites::of(plan, covered, mask, whole.extent[0], whole.extent[1]).storage, .planes = each_plane(held)};
    };
    const auto mask = plan.required(imaging_padding_role_mask, whole);
    const auto here = side(mask, imaging_padding_role_planes);
    const auto outputs = each_plane([&](std::uint32_t index) { return wanted(index) ? plan.result(imaging_padding_role_padded + index, plan.picture(scheduling_format_any)) : Resource::none; });

    const auto pass = [&](const char* function, std::array<std::uint32_t, 3> grid, scheduling_access access, const Tile_side& there, const imaging_padding& settings, Resource rows) {
        const auto bound = [](std::uint32_t first, std::span<const Resource> planes, scheduling_access use) static {
            return std::views::zip_transform([=](std::uint32_t slot, Resource held) { return texture(slot, held, use); }, std::views::iota(first), planes);
        };
        const auto far = std::span{there.planes}.first(rows == Resource::none ? 0UZ : there.planes.size());
        const std::array fixed{texture(2U * imaging_relief_planes, mask), storage(0U, here.sites), storage(2U, rows), storage(3U, there.sites)};
        const auto arguments = std::views::concat(
            fixed, bound(0U, outputs, access), bound(imaging_relief_planes, here.planes, scheduling_access_read), bound(2U * imaging_relief_planes + 1U, far, scheduling_access_read));
        plan.add({.function = function, .grid = {grid[0], grid[1], grid[2]}, .cut = scheduling_axis_flags_all}, arguments | std::ranges::to<std::vector>(), {.records = {Record{settings}}});
    };
    pass(nearest, {request.width, request.height, 1U}, scheduling_access_written, {}, asked, Resource::none);
    const auto links = asked.continuations > 0U ? std::optional{buffer(asked.continuations * sizeof(imaging_continuation))} : std::nullopt;
    std::ranges::for_each(links, [&](const scheduling_resource& content) {
        const bool leaves = plan.holds(imaging_padding_role_far_mask);
        const auto there = leaves ? side(plan.required(imaging_padding_role_far_mask, whole), imaging_padding_role_far_planes) : here;
        auto carried = asked;
        carried.beyond = leaves ? asked.beyond : packed_float2{static_cast<float>(asked.corner.x), static_cast<float>(asked.corner.y)};
        const auto rows = plan.required(imaging_padding_role_continuations, content);
        pass(continued, {asked.continuations, 1U, 1U}, scheduling_access_updated, there, carried, rows);
    });
    return plan;
}

}

// --- [INTERFACE]

extern "C" auto imaging_padding_plan(const imaging_padding* padding, const scheduling_request* request, void* _Nullable storage, std::size_t size, scheduling_refusal* _Nullable refusal) noexcept
    -> std::size_t {
    return stated([&] { return accepted(*padding, *request).transform([&] { return padded(*padding, *request); }); }, storage, size, refusal);
}
