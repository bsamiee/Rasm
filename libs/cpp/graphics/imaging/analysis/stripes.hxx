#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/primitives.h"
#include "stripes.h"
#ifndef __METAL_VERSION__
#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstdint>
#include <optional>
#include <ranges>
#include <utility>
#include <vector>

#include "graphics/imaging/filters/distance_transform.h"
#include "graphics/imaging/filters/distance_transform.hxx"
#include "graphics/imaging/filters/downsampling.hxx"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/textures.h"
#include "pyramids.hxx"
#include "structure_tensor.h"
#include "structure_tensor.hxx"
#endif

// --- [VALUES] --------------------------------------------------------------------------

CONSTANT uint32_t stripes_constant_stage = 0U;
CONSTANT uint32_t stripes_rounds = 2U;

// --- [TYPES] ---------------------------------------------------------------------------

enum Stripes_stage : uint32_t {
    stripes_stage_descent MEANING("Phases of one level from the level above, or the first texel of all where none is bound"),
    stripes_stage_round MEANING("Each phase moved to what its neighbors expect of it"),
    stripes_stage_finish MEANING("Turns the phases one way up, adds what each corner holds and starts the mean of the row wave along x"),
    stripes_stage_waves MEANING("Turns the waves the same way up"),
    stripes_stage_mean MEANING("Ends the mean of the row wave along y, from the finished phases and the turned waves")
};

struct Rectilinear_axes {
    packed_float2 whole MEANING("Pixels of the whole picture");
    packed_float2 corner MEANING("Its pixel at which the grid begins");
    packed_float2 coarse MEANING("Pixels a texel of the grid spans");
    packed_float2 fine MEANING("Pixels it spans in the columns and in the rows that cross the part with detail");
    packed_float2 start MEANING("Texels before that part");
    packed_float2 length MEANING("Texels of it");

#ifdef __METAL_VERSION__
    static auto stretched(const float2 at, const float2 first, const float2 count, const float2 outside, const float2 inside) -> float2 {
        const float2 within = metal::clamp(at - first, float2(0.0F), count);
        return outside * (at - within) + inside * within;
    }

    auto place(const float2 texels) const -> float2 { return float2(corner) + stretched(texels, float2(start), float2(length), float2(coarse), float2(fine)); }

    auto texel(const float2 point) const -> float2 {
        return stretched(point - float2(corner), float2(start) * float2(coarse), float2(length) * float2(fine), 1.0F / float2(coarse), 1.0F / float2(fine));
    }

    auto scale(const float2 texels) const -> float2 { return metal::select(float2(coarse), float2(fine), texels >= float2(start) && texels < float2(start) + float2(length)); }

    auto aspect(const float2 texels) const -> float { return scale(texels).x / scale(texels).y; }
#endif
};

struct Stripe_pass {
    imaging_stripes rows;
    Rectilinear_axes axes;
    uint32_t level MEANING("Halvings of the grid this pass solves");
};

static_assert(sizeof(Rectilinear_axes) == 48U && sizeof(Stripe_pass) == 168U && alignof(Stripe_pass) == 4U);

#ifndef __METAL_VERSION__
#pragma clang assume_nonnull begin

namespace graphics::imaging {

struct Stripe_grid {
    std::uint32_t width;
    std::uint32_t height;
    Rectilinear_axes axes;

    static auto over(std::uint32_t width, std::uint32_t height, float spacing, float closest = 1.0F) -> Stripe_grid {
        const packed_float2 whole{static_cast<float>(width), static_cast<float>(height)};
        const auto columns = imaging_stripes_side(width, spacing, closest);
        const auto rows = imaging_stripes_side(height, spacing, closest);
        const packed_float2 texel{whole.x / static_cast<float>(columns), whole.y / static_cast<float>(rows)};
        return {.width = columns, .height = rows, .axes = {.whole = whole, .corner = {0.0F, 0.0F}, .coarse = texel, .fine = texel, .start = {0.0F, 0.0F}, .length = {0.0F, 0.0F}}};
    }

    MEANING("The grid with finer texels through a part of it, no finer than leaves a picture its longest side") auto refined(float wanted, const packed_float4& part) const -> Stripe_grid {
        const auto closest = [](float span, float whole, std::uint32_t taken) static {
            return span * whole / std::max(std::max(whole, float{imaging_stripes_most_texels}) - static_cast<float>(taken), 1.0F);
        };
        const auto least = std::max({wanted, closest(part.z - part.x, axes.whole.x, width), closest(part.w - part.y, axes.whole.y, height)});
        const auto texel = std::min({least, axes.coarse.x, axes.coarse.y});
        const auto side = [texel](float whole, float coarse, float first, float last) {
            const auto before = std::floor(first * whole / coarse);
            const auto within = std::ceil((last * whole - before * coarse) / texel);
            return std::array{before, within, before + within + std::ceil(std::max(whole - before * coarse - within * texel, 0.0F) / coarse)};
        };
        const auto [left, columns, across] = side(axes.whole.x, axes.coarse.x, part.x, part.z);
        const auto [above, rows, down] = side(axes.whole.y, axes.coarse.y, part.y, part.w);
        return {
            .width = static_cast<std::uint32_t>(across),
            .height = static_cast<std::uint32_t>(down),
            .axes = {.whole = axes.whole, .corner = axes.corner, .coarse = axes.coarse, .fine = {texel, texel}, .start = {left, above}, .length = {columns, rows}}
        };
    }

    static auto over(std::uint32_t width, std::uint32_t height, const imaging_stripes& rows) -> Stripe_grid { return over(width, height, rows.spacing, imaging_stripes_crowded(rows)); }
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

inline auto traced(scheduling::Plan& plan,
    scheduling::Resource outlines,
    std::uint32_t width,
    std::uint32_t height,
    shading_texture_wrap across = shading_texture_wrap_clamp,
    shading_texture_wrap down = shading_texture_wrap_clamp) -> scheduling::Resource {
    const auto nearest = Nearest_sites::of(plan, {.threshold = 0.5F, .first = 1U, .second = 2U, .complement = 0U, .across = across, .down = down, .texel_size = {1.0F, 1.0F}}, outlines, width, height);
    return plan.run({.function = "imaging_stripe_contours"},
        scheduling::standing_whole(scheduling::plane(scheduling_format_rgba32_float, width, height)),
        {.resources = {outlines, nearest.storage}, .records = {scheduling::Record{nearest.transform}}});
}

inline auto led(scheduling::Plan& plan, const imaging_stripes& rows, std::uint32_t guides, scheduling::Resource picture, std::uint32_t width, std::uint32_t height) -> Rows_lead {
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
    const imaging_stripes& stated,
    const Stripe_grid& grid,
    const Rows_lead& lead,
    scheduling::Resource tone = scheduling::Resource::none,
    const std::optional<Stripe_pairs>& pairs = {}) -> Solved_stripes {
    Stripe_pass pass{.rows = stated, .axes = grid.axes, .level = 0U};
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
    const auto carried = stated.course.slack > 0.0F && counted.previous != scheduling::Resource::none && turned.previous != scheduling::Resource::none
                             ? plan.run({.function = "imaging_stripe_history"}, content, {.resources = {waves, lead.motion, counted.previous, turned.previous}, .records = {scheduling::Record{pass}}})
                             : scheduling::Resource::none;
    const auto settled =
        std::ranges::fold_left(std::views::indices(static_cast<std::uint32_t>(levels.size())) | std::views::reverse, scheduling::Resource::none, [&](scheduling::Resource above, std::uint32_t level) {
            return std::ranges::fold_left(std::views::indices(stripes_rounds),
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
