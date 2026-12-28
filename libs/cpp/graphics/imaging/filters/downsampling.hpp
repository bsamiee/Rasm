#pragma once

#include <algorithm>
#include <bit>
#include <cstdint>
#include <ranges>
#include <utility>
#include <vector>

#include "downsampling.h"
#include "graphics/scheduling/plan.hpp"

#pragma clang assume_nonnull begin

namespace graphics::imaging {

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto level_of(scheduling_resource content, std::uint32_t level) -> scheduling_resource {
    content.extent[0] = std::max(content.extent[0] >> level, 1U);
    content.extent[1] = std::max(content.extent[1] >> level, 1U);
    content.levels = 1U;
    content.step = std::max(content.step, 1U) << level;
    return content;
}

constexpr auto most_levels(const scheduling_resource& content) -> std::uint32_t { return static_cast<std::uint32_t>(std::bit_width(std::max(content.extent[0], content.extent[1]))); }

inline auto halvings(const scheduling_resource& picture) -> std::vector<scheduling_resource> {
    const auto count = static_cast<std::uint32_t>(std::bit_width(std::max(picture.extent[0], picture.extent[1]) - 1U));
    return std::ranges::fold_left(std::views::indices(count), std::vector{picture}, [](std::vector<scheduling_resource> held, std::uint32_t) static {
        held.push_back(scheduling::halved(held.back()));
        return held;
    });
}

inline auto downsampled(
    scheduling::Plan& plan, scheduling::Resource picture, scheduling_resource content, std::uint32_t levels, std::uint32_t restrained = 0U, float restraint = 1.0F, bool repeats = false)
    -> scheduling::Resource {
    constexpr std::uint16_t farthest_tap = 3U;
    content.levels = std::clamp(levels, 1U, most_levels(content));
    const auto held = plan.scratch(content);
    std::ranges::for_each(std::views::indices(content.levels), [&](std::uint32_t level) {
        const auto extent = level_of(content, level);
        plan.add({.function = "imaging_downsample", .grid = {extent.extent[0], extent.extent[1], 1U}, .cut = scheduling_axis_flags_all},
            {{.kind = scheduling_argument_kind_texture, .slot = 0U, .resource = std::to_underlying(held), .access = scheduling_access_written, .level = level + 1U},
                {.kind = scheduling_argument_kind_texture,
                    .slot = 1U,
                    .resource = std::to_underlying(level == 0U ? picture : held),
                    .access = scheduling_access_read,
                    .level = level,
                    .reach = {farthest_tap + 1U, farthest_tap + 1U}}},
            {.records = {scheduling::Record{Imaging_downsample{.restraint = level < restrained ? restraint : 0.0F, .repeats = repeats ? 1U : 0U}}}});
    });
    return held;
}

}

#pragma clang assume_nonnull end
