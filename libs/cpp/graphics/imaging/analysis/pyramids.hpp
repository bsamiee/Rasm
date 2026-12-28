#pragma once

#include <algorithm>
#include <array>
#include <bit>
#include <cstdint>
#include <iterator>
#include <ranges>
#include <utility>
#include <vector>

#include "graphics/scheduling/plan.hpp"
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

constexpr auto format_ceiling(scheduling_format format) -> float {
    constexpr std::array halves{scheduling_format_r16_float, scheduling_format_rg16_float, scheduling_format_rgba16_float};
    return std::ranges::contains(halves, format) ? 65504.0F : format == scheduling_format_rg11b10_float ? 64512.0F : 0.0F;
}

inline auto fill_levels(scheduling::Plan& plan, scheduling::Resource picture, const scheduling_resource& content, const std::vector<Pyramid_level>& levels, Imaging_pyramid settings) -> void {
    const auto width = content.extent[0];
    const auto height = content.extent[1];
    settings.ceiling = format_ceiling(content.format);
    settings.extent = {width, height};
    const auto totals = plan.scratch(scheduling::buffer(pyramid_scratch_bytes(width, height), true));
    std::vector<scheduling_argument> arguments{
        {.kind = scheduling_argument_kind_texture, .slot = pyramid_level_slots, .resource = std::to_underlying(picture), .access = scheduling_access_read},
        {.kind = scheduling_argument_kind_buffer, .slot = 2U, .resource = std::to_underlying(totals), .access = scheduling_access_updated},
        {.kind = scheduling_argument_kind_memory, .size = pyramid_tile_bytes()}
    };
    std::ranges::transform(levels, std::back_inserter(arguments), [](const Pyramid_level& level) static {
        return scheduling_argument{
            .kind = scheduling_argument_kind_texture, .slot = level.halvings, .resource = std::to_underlying(level.target), .access = scheduling_access_written, .level = level.mip + 1U
        };
    });
    plan.add({.function = "imaging_pyramid",
                 .grid = {pyramid_level_side(width, pyramid_tile_levels), pyramid_level_side(height, pyramid_tile_levels), 1U},
                 .unit = scheduling_unit_groups,
                 .group = {pyramid_tile_threads, pyramid_tile_threads, 1U},
                 .cut = scheduling_axis_flags_all},
        std::move(arguments),
        {.records = {scheduling::Record{settings}}});
}

inline auto leveled(scheduling::Plan& plan, scheduling::Resource picture, scheduling_resource content, std::uint32_t levels, const Imaging_pyramid& settings) -> scheduling::Resource {
    content.levels = std::clamp<std::uint32_t>(levels, 1U, static_cast<std::uint32_t>(std::bit_width(std::max(content.extent[0], content.extent[1]))));
    const auto held = content.source == scheduling_source_caller ? plan.result(content.role, content) : plan.scratch(content);
    const auto each_level = std::views::indices(content.levels) | std::views::transform([held](std::uint32_t level) { return Pyramid_level{.halvings = level, .target = held, .mip = level}; });
    fill_levels(plan, picture, content, each_level | std::ranges::to<std::vector>(), settings);
    return held;
}

inline auto reduced(scheduling::Plan& plan, scheduling::Resource picture, const scheduling_resource& content, std::uint32_t halvings, const Imaging_pyramid& settings) -> scheduling::Resource {
    const auto made = [&] {
        const auto smaller = plan.scratch(scheduling::plane(content.format, pyramid_level_side(content.extent[0], halvings), pyramid_level_side(content.extent[1], halvings)));
        fill_levels(plan, picture, content, {{.halvings = halvings, .target = smaller, .mip = 0U}}, settings);
        return smaller;
    };
    return halvings == 0U ? picture : made();
}

}

#pragma clang assume_nonnull end
