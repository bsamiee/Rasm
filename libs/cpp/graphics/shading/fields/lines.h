#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include <metal_stdlib>

#include "coverage.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/geometry.h"
#include "graphics/shading/textures.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct metal_isolines {
    float interval PARAMETER("1", 0.000001F, INFINITY, "Rise between two lines, in the unit of the field");
    float index_every PARAMETER("1", 1.0F, INFINITY, "Lines from one heavy line to the next");
    float origin MEANING("Level of a heavy line");
    float width PARAMETER("px", 0.0F, INFINITY, "Width of a line");
    float index_width PARAMETER("px", 0.0F, INFINITY, "Width of a heavy line");
    float banding PARAMETER("1", 0.0F, 1.0F, "Share by which the fill takes one color between two lines");
    packed_float2 range MEANING("Levels at the first and last color of the ramp");
    packed_float4 ink;
} metal_isolines;

static_assert(sizeof(metal_isolines) == 48U && alignof(metal_isolines) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
namespace shading {

// --- [ISOLINES]

static inline auto isoline(const float2 field, const float2 widths, const float index_step) -> float {
    constexpr float2 crowded(0.35F, 0.75F);
    const float2 steps(1.0F, index_step);
    const float2 distances = periodic_distance(field.x / steps) * steps;
    const float2 resolved = 1.0F - metal::smoothstep(crowded.x, crowded.y, field.y / steps);
    const float2 ink = resolved * float2(outline_coverage(distances.x, widths.x * field.y, field.y), outline_coverage(distances.y, widths.y * field.y, field.y));
    return metal::max(ink.x, ink.y) * float(field.y > 0.0F);
}

template <typename Scalar, typename Ramp, typename Gap>
static inline auto isoline_band(const Scalar scalar, const Ramp ramp, const metal_isolines lines, const Gap gap) -> float4 {
    constexpr float least_interval = 1e-6F;
    const float2 sample = scalar(int2(0));
    const auto valid = [](const float2 point) { return point.y > 0.0F && metal::isfinite(point.x); };
    const auto covered = [&] {
        const auto slope = [&](const int2 axis) {
            const float2 after = scalar(axis);
            const float2 before = scalar(-axis);
            const float forward = valid(after) ? metal::abs(after.x - sample.x) : INFINITY;
            const float backward = valid(before) ? metal::abs(sample.x - before.x) : INFINITY;
            const float width = metal::min(forward, backward);
            return metal::isfinite(width) ? width : 0.0F;
        };
        const float interval = metal::max(lines.interval, least_interval);
        const float level = (sample.x - lines.origin) / interval;
        const float footprint = (slope(int2(1, 0)) + slope(int2(0, 1))) / interval;
        const float marks = isoline(float2(level, footprint), float2(lines.width, lines.index_width), metal::max(lines.index_every, 1.0F));
        const float mapped = metal::mix(sample.x, lines.origin + (metal::floor(level) + 0.5F) * interval, lines.banding);
        const float tone = metal::saturate(safe_div(mapped - lines.range[0], lines.range[1] - lines.range[0], metal::step(lines.range[0], mapped)));
        const float4 color = ramp_sample(ramp, 0U, ramp.get_width(), 0.0F, tone);
        const float coverage = marks > 0.0F ? marks * (1.0F - metal::saturate(gap())) : 0.0F;
        return metal::saturate(sample.y) * source_over(premultiply(color), with_coverage(float4(lines.ink), coverage));
    };
    return valid(sample) ? covered() : float4(0.0F);
}

}

#endif
