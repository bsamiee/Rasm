#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "stripes.h"
#ifndef __METAL_VERSION__
#include <algorithm>
#include <bit>
#include <cmath>
#include <cstdint>
#include <optional>
#include <ranges>
#include <utility>
#include <vector>

#include "graphics/imaging/filters/distance_transform.h"
#include "graphics/imaging/filters/distance_transform.hpp"
#include "graphics/imaging/filters/downsampling.hpp"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/textures.h"
#include "pyramids.hpp"
#include "structure_tensor.h"
#include "structure_tensor.hpp"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { stripes_constant_stage = 0, stripes_rounds = 2 };

// --- [TYPES] ---------------------------------------------------------------------------

enum Stripes_stage : uint32_t {
    stripes_stage_descent MEANING("Phases of one level from the level above, or the first texel of all where none is bound"),
    stripes_stage_round MEANING("Each phase moved to what its neighbors expect of it"),
    stripes_stage_finish MEANING("Turns the phases one way up, adds what each corner holds and starts the mean of the row wave along x"),
    stripes_stage_waves MEANING("Turns the waves the same way up"),
    stripes_stage_mean MEANING("Ends the mean of the row wave along y, from the finished phases and the turned waves")
};

struct Stripe_part {
    packed_float2 first MEANING("Where a grid begins in a picture, in shares of its sides");
    packed_float2 span MEANING("Shares of them it covers");
#ifdef __METAL_VERSION__
    auto at(const float2 share) const -> float2 { return float2(first) + float2(span) * share; }
#endif
};

struct Stripe_pass {
    Stripes rows;
    uint32_t level MEANING("Halvings of the grid this pass solves");
    Stripe_part part MEANING("What the grid covers of the pictures that lead it");
    Stripe_part last MEANING("What it covers of the rows it goes on from: those of the frame before, or those solved around it");
};

static_assert(sizeof(Stripe_part) == 16U && sizeof(Stripe_pass) == 152U && alignof(Stripe_pass) == 4U);

#ifndef __METAL_VERSION__
#pragma clang assume_nonnull begin

namespace graphics::imaging {

inline constexpr Stripe_part whole_part{.first = {0.0F, 0.0F}, .span = {1.0F, 1.0F}};

struct Stripe_grid {
    std::uint32_t width;
    std::uint32_t height;
    float spacing;
    Stripe_part part{whole_part};

    static auto over(std::uint32_t width, std::uint32_t height, float spacing, float closest = 1.0F, const Stripe_part& part = whole_part) -> Stripe_grid {
        const auto side = [&](std::uint32_t whole, float share) {
            return imaging_stripes_side(std::max(static_cast<std::uint32_t>(std::nearbyint(share * static_cast<float>(whole))), 1U), spacing, closest);
        };
        const auto columns = side(width, part.span.x);
        return {.width = columns, .height = side(height, part.span.y), .spacing = spacing * static_cast<float>(columns) / (part.span.x * static_cast<float>(width)), .part = part};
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
    scheduling::Resource stripes{};
    scheduling::Resource waves{};
};

struct Stripe_pairs {
    std::uint32_t first;
    std::uint32_t stripes;
    std::uint32_t waves;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto traced(scheduling::Plan& plan,
    scheduling::Resource outlines,
    std::uint32_t width,
    std::uint32_t height,
    metal_wrap_mode_code across = metal_wrap_mode_code_clamp,
    metal_wrap_mode_code down = metal_wrap_mode_code_clamp) -> scheduling::Resource {
    const auto nearest =
        Nearest_sites::of(plan, {.threshold = 0.5F, .first = 1U, .second = 2U, .complement = 0U, .across = across, .down = down, .texel_size = {1.0F, 1.0F}}, outlines, width, height);
    return plan.run({.function = "imaging_stripe_contours"},
        scheduling::standing_whole(scheduling::plane(scheduling_format_rgba32_float, width, height)),
        {.resources = {outlines, nearest.storage}, .records = {scheduling::Record{nearest.transform}}});
}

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
    const auto contours = lines != scheduling::Resource::none ? traced(plan, lines, width, height) : scheduling::Resource::none;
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

inline auto stripes(scheduling::Plan& plan,
    const Stripes& stated,
    const Stripe_grid& grid,
    const Rows_lead& lead,
    scheduling::Resource tone = scheduling::Resource::none,
    const std::optional<Stripe_pairs>& pairs = {},
    const Solved_stripes& around = {}) -> Solved_stripes {
    Stripe_pass pass{.rows = stated, .level = 0U, .part = grid.part, .last = whole_part};
    pass.rows.spacing = grid.spacing;
    const auto content = scheduling::plane(scheduling_format_rgba32_float, grid.width, grid.height);
    const auto levels = halvings(content);
    const auto kept = [&](std::uint32_t number, std::uint32_t Stripe_pairs::* role) {
        return pairs ? plan.kept(pairs->first + number, scheduling::as_role(*pairs.*role, content)) : scheduling::Kept{.previous = scheduling::Resource::none, .next = plan.scratch(content)};
    };
    const auto counted = kept(0U, &Stripe_pairs::stripes);
    const auto turned = kept(1U, &Stripe_pairs::waves);
    const auto staged = [&](Stripes_stage stage, std::uint32_t level, scheduling::Resource target, std::vector<scheduling::Resource> bound) {
        pass.level = level;
        const auto written = target != scheduling::Resource::none ? target : plan.scratch(levels[level]);
        plan.update({.function = "imaging_stripes", .grid = {levels[level].extent[0], levels[level].extent[1], 1U}, .cut = scheduling_axis_flags_all},
            written,
            {.resources = std::move(bound), .records = {scheduling::Record{pass}}, .constants = {scheduling::constant(stripes_constant_stage, stage)}},
            scheduling_access_written);
        return written;
    };
    const auto waves = plan.run({.function = "imaging_stripe_waves"}, content, {.resources = {lead.directions, tone, lead.outlines}, .records = {scheduling::Record{pass}}});
    const auto going_on = [&](scheduling::Resource motion, const Solved_stripes& last, scheduling::Resource under, const Stripe_pass& from) {
        return last.stripes != scheduling::Resource::none && last.waves != scheduling::Resource::none && from.rows.course.slack > 0.0F
                   ? plan.run({.function = "imaging_stripe_history"}, content, {.resources = {waves, motion, last.stripes, last.waves, under}, .records = {scheduling::Record{from}}})
                   : under;
    };
    const auto remembered = going_on(lead.motion, {.stripes = counted.previous, .waves = turned.previous}, scheduling::Resource::none, pass);
    auto within = pass;
    within.last = grid.part;
    within.rows.course.slack = std::max(stated.course.slack, 0.5F);
    const auto carried = going_on(scheduling::Resource::none, around, remembered, within);
    const auto settled = std::ranges::fold_left(std::views::indices(static_cast<std::uint32_t>(levels.size())) | std::views::reverse, scheduling::Resource::none, [&](scheduling::Resource above, std::uint32_t level) {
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
#endif
