#pragma once

#include <metal_stdlib>

#include "graphics/shading/fields.h"
#include "graphics/shading/noise.h"

#pragma METAL fp math_mode(relaxed)

// --- [CONSTANTS] -----------------------------------------------------------------------

constant bool has_dry_substrate [[function_constant(0)]];

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto dry_tooth(const float2 page, const metal::texture2d<float> substrate, const float4 bounds, const float2 height) -> float {
    constexpr metal::sampler lookup(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    return metal::saturate((substrate.sample(lookup, (page - bounds.xy) / bounds.zw).r - height.x) / height.y);
}

static inline auto dry_threshold(const float2 page, const float2 tilt, const float4 medium, const float4 paper, const uint seed, const float tooth) -> float {
    const float2 at = page / medium.x;
    const float2 grain(gradient_noise(at, seed), gradient_noise(at * 2.73F, seed + 1U));
    const float grit = metal::mix(grain.x, grain.y, paper.z);
    const float surface = has_dry_substrate ? 1.0F - tooth - 0.125F * grit : 0.5F - 0.5F * grit;
    return metal::saturate(surface - metal::dot(tilt, grain) * medium.z);
}

static inline auto dry_contact(const float pressure, const float threshold, const float4 medium, const float softness) -> float {
    const float force = metal::fast::powr(metal::saturate(pressure), medium.y);
    const float contact = softness > 0.0F ? smootherstep(metal::max(0.0F, threshold - softness), metal::min(1.0F, threshold + softness), force) : metal::step(threshold, force);
    return force > 0.0F ? contact * medium.w : 0.0F;
}
