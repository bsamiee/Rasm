#pragma once

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <ranges>

#include "graphics/scheduling/plan.hpp"
#include "stripes.h"

#pragma clang assume_nonnull begin

namespace graphics::imaging {

// --- [TYPES] ---------------------------------------------------------------------------

struct Stripe_grid {
    std::uint32_t width;
    std::uint32_t height;
    float spacing;

    static auto over(std::uint32_t width, std::uint32_t height, float spacing) -> Stripe_grid {
        constexpr auto texels_per_row = 4.0F;
        const auto ratio = std::min(texels_per_row / spacing, 1.0F);
        const auto scaled = [&](std::uint32_t side) { return std::max(static_cast<std::uint32_t>(std::ceil(ratio * static_cast<float>(side))), 1U); };
        return {.width = scaled(width), .height = scaled(height), .spacing = spacing * static_cast<float>(scaled(width)) / static_cast<float>(width)};
    }
};

struct Solved_stripes {
    scheduling::Resource stripes;
    scheduling::Resource waves;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto stripes(scheduling::Plan& plan, Stripes record, const Stripe_grid& grid, scheduling::Resource directions, scheduling::Resource tone = scheduling::Resource::none) -> Solved_stripes {
    record.spacing = grid.spacing;
    const auto staged = [&](Stripes_stage stage, std::uint32_t level, scheduling::Resource first, scheduling::Resource second) {
        record.level = level;
        const std::array constants{scheduling_constant{.index = stripes_constant_stage, .value = stage, .type = scheduling_constant_type_uint}};
        const auto side = [&](std::uint32_t whole) { return (whole + (1U << level) - 1U) >> level; };
        return plan.run({.function = "imaging_stripes", .constants = constants.data(), .constant_count = constants.size()},
            scheduling::plane(scheduling_format_rgba32_float, side(grid.width), side(grid.height)),
            {.resources = {first, second}, .records = {scheduling::Record{record}}});
    };
    const auto waves = staged(stripes_stage_waves, 0U, directions, tone);
    const auto levels = static_cast<std::uint32_t>(std::bit_width(std::max(grid.width, grid.height) - 1U)) + 1U;
    const auto settled = std::ranges::fold_left(std::views::indices(levels) | std::views::reverse, scheduling::Resource::none, [&](scheduling::Resource above, std::uint32_t level) {
        return std::ranges::fold_left(std::views::indices(static_cast<std::uint32_t>(stripes_rounds)),
            staged(stripes_stage_descent, level, waves, above),
            [&](scheduling::Resource held, std::uint32_t) { return staged(stripes_stage_round, level, waves, held); });
    });
    return {.stripes = staged(stripes_stage_finish, 0U, waves, settled), .waves = waves};
}

}

#pragma clang assume_nonnull end
