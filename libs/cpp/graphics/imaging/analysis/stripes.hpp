#pragma once

#include <algorithm>
#include <array>
#include <bit>
#include <cstdint>
#include <optional>
#include <ranges>
#include <utility>
#include <vector>

#include "graphics/imaging/filters/distance_transform.h"
#include "graphics/imaging/filters/distance_transform.hpp"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/textures.h"
#include "pyramids.hpp"
#include "stripes.h"
#include "structure_tensor.h"
#include "structure_tensor.hpp"

#pragma clang assume_nonnull begin

namespace graphics::imaging {

// --- [TYPES] ---------------------------------------------------------------------------

struct Stripe_grid {
    std::uint32_t width;
    std::uint32_t height;
    float spacing;

    static auto over(std::uint32_t width, std::uint32_t height, float spacing, float closest = 1.0F) -> Stripe_grid {
        const auto columns = imaging_stripes_side(width, spacing, closest);
        return {.width = columns, .height = imaging_stripes_side(height, spacing, closest), .spacing = spacing * static_cast<float>(columns) / static_cast<float>(width)};
    }

    static auto over(std::uint32_t width, std::uint32_t height, const Stripes& rows) -> Stripe_grid { return over(width, height, rows.spacing, imaging_stripes_crowded(rows)); }
};

struct Rows_lead {
    scheduling::Resource directions{};
    scheduling::Resource outlines{};
    scheduling::Resource contours{};
    scheduling::Resource motion{};
};

struct Solved_stripes {
    scheduling::Resource stripes;
    scheduling::Resource waves;
};

struct Stripe_pairs {
    std::uint32_t first;
    std::uint32_t stripes;
    std::uint32_t waves;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto led(scheduling::Plan& plan, const Stripes& rows, std::uint32_t guides, scheduling::Resource picture, std::uint32_t width, std::uint32_t height) -> Rows_lead {
    const auto& course = rows.course;
    const auto content = scheduling::plane(scheduling_format_rgba16_float, width, height);
    const imaging_structure structure{.deviation = course.smoothing * static_cast<float>(std::min(width, height)), .faint = course.faint};
    const auto supplied = [&](imaging_guide guide) { return plan.supplied(guides + guide, scheduling::plane(scheduling_format_any, width, height)); };
    const auto drawn = supplied(imaging_guide_outlines);
    const bool finds = drawn == scheduling::Resource::none && picture != scheduling::Resource::none && course.contrast > 0.0F;
    const auto lined = [&] {
        const auto halvings = static_cast<std::uint32_t>(std::bit_width(static_cast<std::uint32_t>(std::max(structure.deviation, 1.0F)))) - 1U;
        const auto smooth = finds ? reduced(plan, picture, content, halvings, {}) : scheduling::Resource::none;
        return plan.run({.function = "imaging_stripe_outlines"}, content, {.resources = {drawn, smooth}, .records = {scheduling::Record{rows}}});
    };
    const auto lines = finds || drawn != scheduling::Resource::none ? lined() : scheduling::Resource::none;
    const auto traced = [&] {
        const auto nearest = Nearest_sites::of(plan,
            {.threshold = 0.5F, .first = 1U, .second = 2U, .complement = 0U, .across = metal_wrap_mode_code_clamp, .down = metal_wrap_mode_code_clamp, .texel_size = {1.0F, 1.0F}},
            lines,
            width,
            height);
        return plan.run({.function = "imaging_stripe_contours"},
            scheduling::plane(scheduling_format_rgba32_float, width, height),
            {.resources = {lines, nearest.storage}, .records = {scheduling::Record{nearest.transform}}});
    };
    const auto contours = lines != scheduling::Resource::none ? traced() : scheduling::Resource::none;
    const auto outlines = finds ? lines : drawn;
    const auto stated = supplied(imaging_guide_form);
    const auto measured = [&] {
        const auto made = guided(plan, guides, picture, content, structure, outlines);
        return made != scheduling::Resource::none ? plan.delivered(guides + imaging_guide_form, made) : made;
    };
    const auto directed = [&] {
        return course.bordering > 0.0F && contours != scheduling::Resource::none
                   ? plan.run({.function = "imaging_stripe_borders"}, content, {.resources = {contours}, .records = {scheduling::Record{rows}}})
               : stated != scheduling::Resource::none ? stated
                                                      : measured();
    };
    return {.directions = course.following > 0.0F ? directed() : scheduling::Resource::none, .outlines = outlines, .contours = contours, .motion = supplied(imaging_guide_motion)};
}

inline auto stripes(
    scheduling::Plan& plan, Stripes rows, const Stripe_grid& grid, const Rows_lead& lead, scheduling::Resource tone = scheduling::Resource::none, const std::optional<Stripe_pairs>& pairs = {})
    -> Solved_stripes {
    rows.spacing = grid.spacing;
    const auto content = scheduling::plane(scheduling_format_rgba32_float, grid.width, grid.height);
    const auto kept = [&](std::uint32_t number, std::uint32_t Stripe_pairs::* role) {
        return pairs ? plan.kept(pairs->first + number, scheduling::as_role(*pairs.*role, content)) : scheduling::Kept{.previous = scheduling::Resource::none, .next = plan.scratch(content)};
    };
    const auto counted = kept(0U, &Stripe_pairs::stripes);
    const auto turned = kept(1U, &Stripe_pairs::waves);
    const auto staged = [&](Stripes_stage stage, std::uint32_t level, scheduling::Resource target, std::vector<scheduling::Resource> bound) {
        rows.level = level;
        const auto side = [&](std::uint32_t whole) { return (whole + (1U << level) - 1U) >> level; };
        const std::array sides{side(grid.width), side(grid.height)};
        const auto written = target != scheduling::Resource::none ? target : plan.scratch(scheduling::plane(content.format, sides[0], sides[1]));
        plan.update({.function = "imaging_stripes", .grid = {sides[0], sides[1], 1U}, .cut = scheduling_axis_flags_all},
            written,
            {.resources = std::move(bound), .records = {scheduling::Record{rows}}, .constants = {scheduling::constant(stripes_constant_stage, stage)}},
            scheduling_access_written);
        return written;
    };
    const auto waves = plan.run({.function = "imaging_stripe_waves"}, content, {.resources = {lead.directions, tone, lead.outlines}, .records = {scheduling::Record{rows}}});
    const auto carried = rows.course.slack > 0.0F && counted.previous != scheduling::Resource::none && turned.previous != scheduling::Resource::none
                             ? plan.run({.function = "imaging_stripe_history"}, content, {.resources = {waves, lead.motion, counted.previous, turned.previous}, .records = {scheduling::Record{rows}}})
                             : scheduling::Resource::none;
    const auto levels = static_cast<std::uint32_t>(std::bit_width(std::max(grid.width, grid.height) - 1U)) + 1U;
    const auto settled = std::ranges::fold_left(std::views::indices(levels) | std::views::reverse, scheduling::Resource::none, [&](scheduling::Resource above, std::uint32_t level) {
        return std::ranges::fold_left(std::views::indices(static_cast<std::uint32_t>(stripes_rounds)),
            staged(stripes_stage_descent, level, scheduling::Resource::none, {waves, above, carried}),
            [&](scheduling::Resource held, std::uint32_t) { return staged(stripes_stage_round, level, scheduling::Resource::none, {waves, held, carried}); });
    });
    const auto finished = staged(stripes_stage_finish, 0U, scheduling::Resource::none, {waves, settled});
    const auto upright = staged(stripes_stage_waves, 0U, turned.next, {waves, settled});
    return {.stripes = staged(stripes_stage_mean, 0U, counted.next, {upright, finished}), .waves = upright};
}

}

#pragma clang assume_nonnull end
