#pragma once

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstdint>
#include <optional>
#include <ranges>
#include <utility>
#include <vector>

#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/motion.h"
#include "stripes.h"

#pragma clang assume_nonnull begin

namespace graphics::imaging {

// --- [TYPES] ---------------------------------------------------------------------------

struct Stripe_grid {
    std::uint32_t width;
    std::uint32_t height;
    float spacing;

    static auto over(std::uint32_t width, std::uint32_t height, float spacing, float closest = 1.0F) -> Stripe_grid {
        constexpr auto texels_per_row = 4.0F;
        constexpr auto fewest_texels = 2.5F;
        const auto ratio = std::min(std::max(texels_per_row, fewest_texels * closest) / spacing, 1.0F);
        const auto scaled = [&](std::uint32_t side) { return std::max(static_cast<std::uint32_t>(std::ceil(ratio * static_cast<float>(side))), 1U); };
        return {.width = scaled(width), .height = scaled(height), .spacing = spacing * static_cast<float>(scaled(width)) / static_cast<float>(width)};
    }

    static auto over(std::uint32_t width, std::uint32_t height, const Stripes& rows) -> Stripe_grid {
        return over(width, height, rows.spacing, std::clamp(std::pow(rows.middle, -rows.crowding.x), 1.0F, rows.reach));
    }
};

struct Solved_stripes {
    scheduling::Resource stripes;
    scheduling::Resource waves;
};

struct Stripe_pairs {
    std::uint32_t stripes;
    std::uint32_t waves;
};

struct Stripe_frame {
    scheduling::Resource outlines{};
    scheduling::Resource motion{};
    motion_field field{};
    std::optional<Stripe_pairs> pairs{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto stripes(
    scheduling::Plan& plan, Stripes record, const Stripe_grid& grid, scheduling::Resource directions, scheduling::Resource tone = scheduling::Resource::none, const Stripe_frame& frame = {})
    -> Solved_stripes {
    using scheduling::Resource;
    record.spacing = grid.spacing;
    const auto content = scheduling::plane(scheduling_format_rgba32_float, grid.width, grid.height);
    const auto kept = [&](std::uint32_t Stripe_pairs::* pair) {
        const auto paired = [&](const Stripe_pairs& pairs) {
            auto held = content;
            held.role = pairs.*pair;
            return plan.kept(held.role, held);
        };
        return frame.pairs ? paired(*frame.pairs) : scheduling::Kept{.previous = Resource::none, .next = plan.scratch(content)};
    };
    const auto rows = kept(&Stripe_pairs::stripes);
    const auto turned = kept(&Stripe_pairs::waves);
    const auto staged = [&](Stripes_stage stage, std::uint32_t level, Resource target, std::vector<Resource> bound) {
        record.level = level;
        const std::array constants{scheduling_constant{.index = stripes_constant_stage, .value = stage, .type = scheduling_constant_type_uint}};
        const auto side = [&](std::uint32_t whole) { return (whole + (1U << level) - 1U) >> level; };
        const std::array sides{side(grid.width), side(grid.height)};
        const auto written = target != Resource::none ? target : plan.scratch(scheduling::plane(content.format, sides[0], sides[1]));
        plan.update({.function = "imaging_stripes", .constants = constants.data(), .constant_count = constants.size(), .grid = {sides[0], sides[1], 1U}, .cut = scheduling_axis_flags_all},
            written,
            {.resources = std::move(bound), .records = {scheduling::Record{record}}},
            scheduling_access_written);
        return written;
    };
    const auto waves = plan.run({.function = "imaging_stripe_waves"}, content, {.resources = {directions, tone, frame.outlines}, .records = {scheduling::Record{record}}});
    const auto carried = record.slack > 0.0F && rows.previous != Resource::none && turned.previous != Resource::none
                             ? plan.run({.function = "imaging_stripe_history"},
                                   content,
                                   {.resources = {waves, frame.motion, rows.previous, turned.previous}, .records = {scheduling::Record{record}, scheduling::Record{frame.field}}})
                             : Resource::none;
    const auto levels = static_cast<std::uint32_t>(std::bit_width(std::max(grid.width, grid.height) - 1U)) + 1U;
    const auto settled = std::ranges::fold_left(std::views::indices(levels) | std::views::reverse, Resource::none, [&](Resource above, std::uint32_t level) {
        return std::ranges::fold_left(std::views::indices(static_cast<std::uint32_t>(stripes_rounds)),
            staged(stripes_stage_descent, level, Resource::none, {waves, above, carried}),
            [&](Resource held, std::uint32_t) { return staged(stripes_stage_round, level, Resource::none, {waves, held, carried}); });
    });
    const auto finished = staged(stripes_stage_finish, 0U, Resource::none, {waves, settled});
    const auto upright = staged(stripes_stage_waves, 0U, turned.next, {waves, settled});
    return {.stripes = staged(stripes_stage_mean, 0U, rows.next, {upright, finished}), .waves = upright};
}

}

#pragma clang assume_nonnull end
