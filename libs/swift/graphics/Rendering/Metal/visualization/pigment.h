#pragma once

#include <metal_stdlib>

#include "graphics/shading/fields.h"
#include "graphics/shading/noise.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto dry_deposit(const float2 position, const float pressure, const float2 tilt, const float4 medium, const float4 paper, const uint seed) -> float {
    const float2 at = (position + paper.xy) / medium.x;
    const float2 shifted = at + tilt * medium.z;
    const float peaks = gradient_noise(2, float4(shifted, 0.0F, 0.0F), seed);
    const float grit = gradient_noise(2, float4(at * 2.73F, 0.0F, 0.0F), seed + 1U);
    const float height = metal::mix(peaks, grit, paper.z);
    const float coverage = metal::fast::powr(metal::saturate(pressure), medium.y);
    return smootherstep(height - paper.w, height + paper.w, coverage) * medium.w;
}
