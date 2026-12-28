#pragma once

#ifdef __METAL_VERSION__
#include "primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

namespace shading {

struct Ray_segment {
    float3 origin;
    float3 direction;

    operator Ray() const { return {origin, direction}; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PROJECTIONS]

static inline auto inside_extent(const float2 pixel, const uint2 size) -> bool { return metal::all(pixel >= 0.0F) && metal::all(pixel < float2(size)); }

static inline auto clip_to_ndc(const float2 pixel, const float2 size) -> float2 { return pixel / size * float2(2.0F, -2.0F) + float2(-1.0F, 1.0F); }

static inline auto ndc_to_pixel(const float2 ndc, const float2 size) -> float2 { return (ndc * float2(0.5F, -0.5F) + 0.5F) * size; }

static inline auto on_screen(const float4 clip, const uint2 size) -> float4 { return float4(ndc_to_pixel(clip.xy / clip.w, float2(size)), clip.z / clip.w, clip.w); }

}

#endif
