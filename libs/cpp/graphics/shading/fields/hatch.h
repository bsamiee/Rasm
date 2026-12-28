#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "strokes.h"
#ifdef __METAL_VERSION__
#include "discs.h"
#include "gradient_noise.h"
#include "graphics/shading/numerics/iteration.h"
#include "lines.h"
#include "signed_distance.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { hatch_most_dashes = 6 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct hatch_family {
    float angle PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Direction of the lines, turning from the right of the paper to its top") USUAL(-1.5707963F, 1.5707963F);
    packed_float2 origin MEANING("Point of the paper one line passes through and its first dash begins at");
    float spacing PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Distance from one line to the next. One line is left where it is wider than the paper");
    float shift PARAMETER(parameter_unit_drawing, -INFINITY, INFINITY, "Way along the line by which each next one begins later");
    float pen PARAMETER(parameter_unit_pixel, 0.0F, INFINITY, "Width of a line at full darkness at any distance. 0 takes the share of the spacing the marks state") USUAL(0.0F, 8.0F);
    float wander PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Share of the spacing a line strays to a side");
    float wave PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Spacings along a line from one stray to the next") USUAL(1.0F, 16.0F);
    Stroke_marks marks;
    uint32_t dashes PARAMETER(parameter_unit_one, 0U, hatch_most_dashes, "Lengths that repeat along each line. 0 draws the strokes the marks state");
    float lengths PARAMETER(parameter_unit_drawing, -INFINITY, INFINITY, "Lengths along the line in order, drawn above 0, left open below 0, and a round dot at 0")[hatch_most_dashes];
} hatch_family;

static_assert(sizeof(hatch_family) == 96U && alignof(hatch_family) == 4U);
static_assert(__builtin_offsetof(hatch_family, marks) == 32U && __builtin_offsetof(hatch_family, lengths) == 72U);

#ifdef __METAL_VERSION__
namespace shading {

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] static inline auto hatch_dashes(const hatch_family family, const Ruled_place place, const float width, const float round) -> float {
    struct Drawn {
        float start;
        float lines;
        float dots;
    };

    const float inverse = 1.0F / family.spacing;
    const float skew = family.shift * inverse;
    const float2 reach(metal::abs(place.along.x) + metal::abs(place.along.y), metal::abs(place.across.x) + metal::abs(place.across.y));
    const float period = inverse * fold(Steps<hatch_most_dashes>(family.dashes), 0.0F, [&](const uint index, const float sum) { return sum + metal::abs(family.lengths[index]); });
    const float crowded = metal::smoothstep(0.5F, 1.0F, metal::max(reach.x / metal::max(period, FLT_MIN), reach.y));
    const auto row = [&](const float line) {
        const float along = place.cell.x - skew * line;
        const float spread = reach.x + metal::abs(skew) * metal::max(reach.y - 1.0F, 0.0F);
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
    const Drawn below = row(lower);
    const auto resolved = [&] { return ruled(lower, below) + ruled(lower + 1.0F, row(lower + 1.0F)); };
    const auto averaged = [&] {
        const float dots = fold(Steps<hatch_most_dashes>(family.dashes), 0.0F, [&](const uint index, const float sum) { return sum + float(family.lengths[index] == 0.0F); });
        return strip_coverage(place.cell.y, reach.y, width) * below.lines + dots * M_PI_4_F * round * round / period;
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
    const float strayed = family.wander > 0.0F ? family.wander * gradient_noise(float2(at.x / metal::max(family.wave, FLT_EPSILON), metal::round(at.y)), field) : 0.0F;
    const float2 drawn(at.x, at.y + strayed);
    const Stroke_marks marks = family.pen > 0.0F ? with<&Stroke_marks::width>(family.marks, metal::min(family.pen * metal::length(across), 1.0F)) : family.marks;
    const float width = stroke_width(marks, darkness);
    const auto dashed = [&] { return hatch_dashes(family, {drawn, float2(right.x, down.x), across}, width, metal::sqrt(width * marks.width)); };
    const auto stroked = [&] {
        constexpr float overlap = 0.85F;
        const float pitch = metal::max(overlap * marks.length, 1.0F);
        const float skew = family.shift / family.spacing;
        const Ruled_place place{float2((drawn.x - skew * drawn.y) / pitch, drawn.y), (float2(right.x, down.x) - skew * across) / pitch, across};
        return stroke_coverage(marks, place, darkness, field);
    };
    const auto unbroken = [&] { return strip_coverage(drawn.y, metal::abs(across.x) + metal::abs(across.y), width); };
    const bool loose = stroke_ends(marks, darkness) || marks.jitter > 0.0F || marks.thinning > 0.0F;
    return family.dashes > 0U ? dashed() : loose ? stroked() : unbroken();
}

}
#endif
