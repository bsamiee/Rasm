#pragma once

#include <algorithm>
#include <array>
#include <cstdint>
#include <initializer_list>
#include <ranges>
#include <utility>
#include <vector>

#include "data/parameters/vectors.h"
#include "graphics/imaging/filters/downsampling.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/primitives.h"

#include "pyramids.h"

#pragma clang assume_nonnull begin

namespace graphics::imaging {

// --- [TYPES] ---------------------------------------------------------------------------

struct Pyramid_level {
    std::uint32_t halvings;
    scheduling::Resource target;
    std::uint32_t mip;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto region_of(const shading_sample_region& region, std::uint32_t width, std::uint32_t height) -> shading_sample_region {
    const bool everything = region.left == 0 && region.top == 0 && region.right == 0 && region.bottom == 0;
    return everything ? shading_sample_region{.left = 0, .top = 0, .right = static_cast<std::int32_t>(width), .bottom = static_cast<std::int32_t>(height)} : region;
}

constexpr auto region_extent(const shading_sample_region& region) -> std::array<std::uint32_t, 2> {
    const auto length = [](std::int32_t from, std::int32_t to) static { return static_cast<std::uint32_t>(std::max<std::int64_t>(std::int64_t{to} - from, 0)); };
    return {length(region.left, region.right), length(region.top, region.bottom)};
}

inline auto inside_picture(const shading_sample_region& region, const scheduling_request& request) {
    const auto [left, top, right, bottom] = region;
    return scheduling::every(scheduling::sized(request),
        scheduling::within("region.left", left, 0.0, right - 1.0),
        scheduling::within("region.top", top, 0.0, bottom - 1.0),
        scheduling::within("region.right", right, 1.0, request.width),
        scheduling::within("region.bottom", bottom, 1.0, request.height));
}

constexpr auto format_ceiling(scheduling_format format) -> float {
    constexpr std::array halves{scheduling_format_r16_float, scheduling_format_rg16_float, scheduling_format_rgba16_float};
    return std::ranges::contains(halves, format) ? 65504.0F : format == scheduling_format_rg11b10_float ? 64512.0F : 0.0F;
}

template <std::ranges::input_range Levels = std::initializer_list<Pyramid_level>>
inline auto fill_levels(scheduling::Plan& plan, scheduling::Resource picture, const scheduling_resource& content, Levels levels, imaging_pyramid settings) -> void {
    const auto tiles = level_of(content, imaging_pyramid_tile_levels);
    const auto written = [](const Pyramid_level& level) static { return scheduling::texture(level.halvings, level.target, scheduling_access_written, level.mip + 1U); };
    auto arguments = levels | std::views::transform(written) | std::ranges::to<std::vector>();
    const auto deepest = std::ranges::fold_left(arguments | std::views::transform(&scheduling_argument::slot), 0U, std::ranges::max);
    const auto boundaries = std::views::indices(deepest) | std::views::stride(imaging_pyramid_tile_levels) | std::views::drop(1);
    const auto cells = std::ranges::fold_left(boundaries, std::uint64_t{}, [&](std::uint64_t total, std::uint32_t halvings) {
        const auto level = level_of(content, halvings);
        return total + std::uint64_t{level.extent[0]} * level.extent[1];
    });
    arguments.push_back({.kind = scheduling_argument_kind_texture, .slot = imaging_pyramid_level_slots, .resource = std::to_underlying(picture), .access = scheduling_access_read, .reach = {1U, 1U}});
    arguments.push_back(scheduling::storage(2U, plan.scratch(scheduling::buffer<std::uint32_t>(1U, true)), scheduling_access_updated));
    arguments.push_back(scheduling::storage(3U, plan.scratch(scheduling::buffer<packed_float4>(std::max(cells, std::uint64_t{1}))), scheduling_access_updated));
    const float limit = format_ceiling(content.format);
    settings.ceiling = settings.ceiling > 0.0F && limit > 0.0F ? std::min(settings.ceiling, limit) : std::max(settings.ceiling, limit);
    settings.region.right = settings.region.left + static_cast<std::int32_t>(content.extent[0]);
    settings.region.bottom = settings.region.top + static_cast<std::int32_t>(content.extent[1]);
    plan.add({.function = "imaging_pyramid",
                 .grid = {tiles.extent[0], tiles.extent[1], 1U},
                 .unit = scheduling_unit_groups,
                 .group = {imaging_pyramid_tile_threads, imaging_pyramid_tile_threads, 1U},
                 .cut = scheduling_axis_flags_all},
        std::move(arguments),
        {.records = {scheduling::Record{settings}, scheduling::Record{deepest}}});
}

inline auto leveled(scheduling::Plan& plan, scheduling::Resource picture, const scheduling_resource& content, std::uint32_t levels, const imaging_pyramid& settings, std::uint32_t first = 0U)
    -> scheduling::Resource {
    auto finest = level_of(content, first);
    finest.levels = std::clamp(levels, 1U, most_levels(finest));
    const auto held = plan.result(finest);
    const auto each_level = std::views::indices(finest.levels) | std::views::transform([=](std::uint32_t level) { return Pyramid_level{.halvings = first + level, .target = held, .mip = level}; });
    fill_levels(plan, picture, content, each_level, settings);
    return held;
}

inline auto reduced(scheduling::Plan& plan, scheduling::Resource picture, const scheduling_resource& content, std::uint32_t halvings, const imaging_pyramid& settings) -> scheduling::Resource {
    const auto made = [&] {
        const auto smaller = plan.scratch(level_of(content, halvings));
        fill_levels(plan, picture, content, {{.halvings = halvings, .target = smaller, .mip = 0U}}, settings);
        return smaller;
    };
    return halvings == 0U ? picture : made();
}

}

#pragma clang assume_nonnull end
