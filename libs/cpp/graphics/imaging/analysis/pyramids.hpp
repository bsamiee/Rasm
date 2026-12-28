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

constexpr auto format_ceiling(scheduling_format format) -> float {
    constexpr std::array halves{scheduling_format_r16_float, scheduling_format_rg16_float, scheduling_format_rgba16_float};
    return std::ranges::contains(halves, format) ? 65504.0F : format == scheduling_format_rg11b10_float ? 64512.0F : 0.0F;
}

inline auto fill_levels(scheduling::Plan& plan, scheduling::Resource picture, const scheduling_resource& content, const std::vector<Pyramid_level>& levels, Imaging_pyramid settings) -> void {
    const auto width = content.extent[0];
    const auto height = content.extent[1];
    const auto cells = [&](std::uint32_t halvings) { return std::uint64_t{pyramid_level_side(width, halvings)} * pyramid_level_side(height, halvings); };
    settings.ceiling = std::max(settings.ceiling, format_ceiling(content.format));
    settings.extent = {width, height};
    std::vector<scheduling_argument> arguments{
        {.kind = scheduling_argument_kind_texture, .slot = pyramid_level_slots, .resource = std::to_underlying(picture), .access = scheduling_access_read, .reach = {1U, 1U}},
        scheduling::storage(2U, plan.scratch(scheduling::buffer(sizeof(std::uint32_t), true)), scheduling_access_updated),
        scheduling::storage(3U, plan.scratch(scheduling::buffer((cells(pyramid_tile_levels) + cells(2U * pyramid_tile_levels)) * sizeof(packed_float4))), scheduling_access_updated),
        scheduling::memory(0U, (std::uint64_t{pyramid_tile_reach} * pyramid_tile_reach + pyramid_tile_threads * pyramid_tile_threads + 1U) * sizeof(packed_float4))
    };
    std::ranges::transform(
        levels, std::back_inserter(arguments), [](const Pyramid_level& level) static { return scheduling::texture(level.halvings, level.target, scheduling_access_written, level.mip + 1U); });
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
        auto level = scheduling::plane(content.format, pyramid_level_side(content.extent[0], halvings), pyramid_level_side(content.extent[1], halvings));
        level.step = scheduling::step_at(content, halvings);
        const auto smaller = plan.scratch(level);
        fill_levels(plan, picture, content, {{.halvings = halvings, .target = smaller, .mip = 0U}}, settings);
        return smaller;
    };
    return halvings == 0U ? picture : made();
}

inline auto resized(scheduling::Plan& plan, scheduling::Resource picture, const scheduling_resource& content, const scheduling_resource& output) -> scheduling::Resource {
    struct Step {
        const char* function;
        std::uint32_t width;
        std::uint32_t height;
        std::uint32_t taps;
        bool runs;
    };

    const auto [width, height, _] = content.extent;
    const auto narrow = std::min(width, output.extent[0]);
    const auto low = std::min(height, output.extent[1]);
    const bool larger = narrow < output.extent[0] || low < output.extent[1];
    const bool copied = output.source == scheduling_source_caller && output.extent[0] == width && output.extent[1] == height;
    const std::array stated{
        Step{.function = "imaging_area_mean", .width = narrow, .height = height, .taps = width / narrow + 1U, .runs = narrow < width},
        Step{.function = "imaging_area_mean", .width = narrow, .height = low, .taps = height / low + 1U, .runs = low < height},
        Step{.function = "imaging_cubic_upsample", .width = output.extent[0], .height = output.extent[1], .taps = 4U, .runs = larger || copied}
    };
    const auto steps = stated | std::views::filter(&Step::runs) | std::ranges::to<std::vector>();
    return std::ranges::fold_left(steps, picture, [&](scheduling::Resource held, const Step& step) {
        const auto between = scheduling::plane(scheduling_format_rgba16_float, step.width, step.height);
        return plan.run({.function = step.function, .weight = static_cast<float>(step.taps)}, &step == &steps.back() ? output : between, {.resources = {held}});
    });
}

}

#pragma clang assume_nonnull end
