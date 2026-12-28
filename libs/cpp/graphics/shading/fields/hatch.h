#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "strokes.h"
#ifdef __METAL_VERSION__
#include "coverage.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#include "noise.h"
#include "signed_distance.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { hatch_most_dashes = 6 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct hatch_family {
    float angle PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Direction of the lines, turning from the right of the paper to its top") USUAL(-1.5707963F, 1.5707963F);
    packed_float2 origin MEANING("Point of the paper one line passes through and its first dash begins at. A new start nearer the view moves it by whole lines across, and "
                                 "along them by the shift of those lines and whole repeats: all dashes together, or 0.85 of the longest stroke and at least one spacing");
    int32_t line MEANING("Number of the line through the origin, so a pattern started again nearer keeps its strays");
    int32_t repeat MEANING("Number of the repeat that begins at the origin along that line");
    float spacing PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Distance from one line to the next. One line is left where it is wider than the paper");
    float shift PARAMETER(parameter_unit_drawing, -INFINITY, INFINITY, "Way along the line by which each next one begins later");
    float pen PARAMETER(parameter_unit_pixel, 0.0F, INFINITY, "Width of a line at full darkness at any distance. 0 takes the share of the spacing the marks state") USUAL(0.0F, 8.0F);
    float wander PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Share of the spacing a line strays to a side");
    float wave PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Spacings along a line from one stray to the next") USUAL(1.0F, 16.0F);
    Stroke_marks marks;
    uint32_t dashes PARAMETER(parameter_unit_one, 0U, hatch_most_dashes, "Lengths that repeat along each line. 0 draws the strokes the marks state");
    float lengths PARAMETER(parameter_unit_drawing, -INFINITY, INFINITY, "Lengths along the line in order, drawn above 0, left open below 0, and a round dot at 0")[hatch_most_dashes];
} hatch_family;

static_assert(sizeof(hatch_family) == 124U && alignof(hatch_family) == 4U);
static_assert(__builtin_offsetof(hatch_family, marks) == 40U && __builtin_offsetof(hatch_family, lengths) == 100U);

#ifdef __METAL_VERSION__
namespace shading {

// --- [TYPES] ---------------------------------------------------------------------------

struct Hatch_numbers {
    int2 first;

    auto operator()(const int2 mark, const bool ended) const -> int2 { return mark + int2(ended ? first.x : 0, first.y); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto hatch_repeat(const hatch_family family) -> float {
    constexpr float overlap = 0.85F;
    const auto run = [&] { return fold(Steps<hatch_most_dashes>(family.dashes), 0.0F, [&](const uint index, const float sum) { return sum + metal::abs(family.lengths[index]); }) / family.spacing; };
    return family.dashes > 0U ? run() : metal::max(overlap * family.marks.length, 1.0F);
}

[[gnu::always_inline]] static inline auto hatch_dashes(const hatch_family family, const Ruled_place place, const float width, const float round) -> float {
    struct Drawn {
        float start;
        float lines;
        float dots;
    };

    const float inverse = 1.0F / family.spacing;
    const float skew = family.shift * inverse;
    const float2 reach(metal::abs(place.along.x) + metal::abs(place.along.y), metal::abs(place.across.x) + metal::abs(place.across.y));
    const float period = hatch_repeat(family);
    const float crowded = metal::smoothstep(0.5F, 1.0F, metal::max(reach.x / metal::max(period, FLT_MIN), reach.y));
    const auto row = [&](const float line, const float spread) {
        const float along = place.cell.x - skew * line;
        const float beside = place.cell.y - line;
        const auto dot = [&](const float start) {
            const auto resolved = [&] {
                const float2 offset(period * (metal::fract((along - start) / period + 0.5F) - 0.5F), beside);
                const float scale = 2.0F / round;
                return disc_moments(scale * offset, scale * float2(place.along.x, place.across.x), scale * float2(place.along.y, place.across.y)).covered().value;
            };
            return crowded < 1.0F && round > 0.0F ? resolved() : 0.0F;
        };
        return fold(Steps<hatch_most_dashes>(family.dashes), Drawn{0.0F, 0.0F, 0.0F}, [&](const uint index, const Drawn held) {
            const float length = inverse * family.lengths[index];
            const float inked = length > 0.0F ? periodic_area(held.start / period, length / period, along / period, spread / period) : 0.0F;
            return Drawn{held.start + metal::abs(length), held.lines + inked, held.dots + (length == 0.0F ? dot(held.start) : 0.0F)};
        });
    };
    const auto ruled = [&](const float line, const Drawn drawn) { return outline_coverage(place.cell.y - line, width, reach.y) * drawn.lines + drawn.dots; };
    const float lower = metal::floor(place.cell.y);
    const auto resolved = [&] { return ruled(lower, row(lower, reach.x)) + ruled(lower + 1.0F, row(lower + 1.0F, reach.x)); };
    const auto averaged = [&] {
        const float dots = fold(Steps<hatch_most_dashes>(family.dashes), 0.0F, [&](const uint index, const float sum) { return sum + float(family.lengths[index] == 0.0F); });
        return strip_coverage(place.cell.y, reach.y, width) * row(place.cell.y, reach.x + metal::abs(skew) * reach.y).lines + dots * disc_coverage(round, period);
    };
    return metal::saturate(crowded <= 0.0F ? resolved() : crowded >= 1.0F ? averaged() : metal::mix(resolved(), averaged(), crowded));
}

[[gnu::always_inline]] static inline auto hatch_coverage(const hatch_family family, const float2 point, const metal::float2x2 step, const float darkness, const uint field) -> float {
    const float2 heading = bearing(family.angle);
    const float2 side(-heading.y, heading.x);
    const auto along = [&](const float2 paper) { return float2(metal::dot(heading, paper), metal::dot(side, paper)) / family.spacing; };
    const float2 at = along(point - float2(family.origin));
    const float2 right = along(step[0]);
    const float2 down = along(step[1]);
    const float2 across(right.y, down.y);
    const float repeat = hatch_repeat(family);
    const float skew = family.shift / family.spacing;
    const auto wandered = [&] {
        const float wave = metal::max(family.wave, FLT_EPSILON);
        const auto onward = [](const Lattice<2> held, const int count, const float step) {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
            const float steps = float(count);
            const float travel = steps * step;
            return held.shifted(float2(travel, 0.0F)).shifted(float2(metal::fma(steps, step, -travel), 0.0F));
        };
        const Lattice<2> near = lattice_at(float2(at.x / wave, metal::round(at.y))).shifted(float2(0.0F, float(family.line)));
        return family.wander * gradient_noise(onward(onward(near, family.repeat, repeat / wave), family.line, skew / wave), field);
    };
    const float strayed = family.wander > 0.0F ? wandered() : 0.0F;
    const float2 drawn(at.x, at.y + strayed);
    const Stroke_marks marks = family.pen > 0.0F ? with<&Stroke_marks::width>(family.marks, metal::min(family.pen * metal::length(across), 1.0F)) : family.marks;
    const float width = stroke_width(marks, darkness);
    const auto dashed = [&] { return hatch_dashes(family, {drawn, float2(right.x, down.x), across}, width, metal::sqrt(width * marks.width)); };
    const auto stroked = [&] {
        const Ruled_place place{float2((drawn.x - skew * drawn.y) / repeat, drawn.y), (float2(right.x, down.x) - skew * across) / repeat, across};
        return stroke_coverage(marks, place, darkness, field, Hatch_numbers{int2(family.repeat, family.line)});
    };
    const auto unbroken = [&] { return strip_coverage(drawn.y, metal::abs(across.x) + metal::abs(across.y), width); };
    const bool loose = stroke_ends(marks, darkness) || marks.jitter > 0.0F || marks.thinning > 0.0F;
    return family.dashes > 0U ? dashed() : loose ? stroked() : unbroken();
}

}
#endif
