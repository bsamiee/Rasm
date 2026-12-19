#pragma once

#include <metal_stdlib>

#include "materials/surface_words.h"

// --- [MODELS] --------------------------------------------------------------------------

struct Surface_material {
    float4 color;
    float height;
    float2 grain;
    float roughness;
    float metalness;
    float sheen;
    float anisotropy_weight;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto studio_environment(
    const float3 bearing, const float2 roughness_level, const metal::float3x3 colors = metal::float3x3(float3(0.39F, 0.47F, 0.59F), float3(0.56F, 0.42F, 0.30F), float3(0.85F))) -> float3 {
    const float width = roughness_level.x * roughness_level.x;
    const float sky = 0.25F + 0.75F * metal::smoothstep(-0.75F, 0.75F, bearing.y);
    const float edge = metal::fast::exp(-metal::abs(bearing.y + 0.18F) / (0.12F + width));
    const float strip = metal::fast::exp(-metal::abs(bearing.x + 0.37F) / (0.11F + width)) * metal::smoothstep(-0.45F, 0.3F, bearing.y);
    return roughness_level.y * (colors * float3(sky, edge, strip));
}
