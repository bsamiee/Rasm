#pragma once

#ifdef __METAL_VERSION__
#include "graphics/shading/color/spaces.h"
#include "primitives.h"
#include "textures.h"

// --- [TYPES] ---------------------------------------------------------------------------

namespace shading {

struct Ray_segment {
    float3 origin;
    float3 direction;

    operator Ray() const { return {origin, direction}; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [COVERAGE]

static inline auto with_coverage(const float4 color, const float coverage) -> float4 { return premultiply(color, metal::saturate(coverage)); }

// --- [PROJECTIONS]

static inline auto inside_extent(const float2 pixel, const uint2 size) -> bool { return metal::all(pixel >= 0.0F) && metal::all(pixel < float2(size)); }

static inline auto clip_to_ndc(const float2 pixel, const float2 size) -> float2 { return pixel / size * float2(2.0F, -2.0F) + float2(-1.0F, 1.0F); }

static inline auto ndc_to_pixel(const float2 ndc, const float2 size) -> float2 { return (ndc * float2(0.5F, -0.5F) + 0.5F) * size; }

static inline auto on_screen(const float4 clip, const uint2 size) -> float4 { return float4(ndc_to_pixel(clip.xy / clip.w, float2(size)), clip.z / clip.w, clip.w); }

// --- [SURFACE_GEOMETRY]

static inline auto surface_delta(const metal::texture2d<float, metal::access::read> positions, const uint2 position, const float3 center, const int2 offset) -> float3 {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
    const float4 next = clamped(positions, int2(position) + offset);
    const float4 previous = clamped(positions, int2(position) - offset);
    const float3 forward = next.xyz - center;
    const float3 backward = center - previous.xyz;
    const float2 squared(metal::length_squared(forward), metal::length_squared(backward));
    const float2 span = metal::select(float2(INFINITY), squared, float2(next.w, previous.w) > 0.0F && squared > 0.0F);
    return metal::isfinite(metal::min(span.x, span.y)) ? (span.x <= span.y ? forward : backward) : float3(0.0F);
}

}

#endif
