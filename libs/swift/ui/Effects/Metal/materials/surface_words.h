#pragma once

#include <metal_stdlib>

#include "graphics/shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float material_sqrt_three = 1.7320508075688772F;

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto view_ray(const float2 uv, const float aspect, const float4 camera) -> float3 {
    const float3 forward = safe_normalize(camera.xyz);
    const float2 heading = float2(forward.z, -forward.x);
    const float2 across = metal::length_squared(heading) > 1e-6F ? safe_normalize(heading) : float2(1.0F, 0.0F);
    const float3 right(across.x, 0.0F, across.y);
    const float2 screen = (2.0F * uv - 1.0F) * float2(aspect, -1.0F) * camera.w;
    return safe_normalize(metal::float3x3(right, metal::cross(forward, right), forward) * float3(screen, 1.0F));
}

static inline auto studio_environment(
    const float3 bearing, const float2 roughness_level, const metal::float3x3 colors = metal::float3x3(float3(0.39F, 0.47F, 0.59F), float3(0.56F, 0.42F, 0.30F), float3(0.85F))) -> float3 {
    const float2 rise = metal::smoothstep(float2(-0.75F, -0.45F), float2(0.75F, 0.3F), bearing.yy);
    const float2 glow = metal::fast::exp(-metal::abs(bearing.yx + float2(0.18F, 0.37F)) / (float2(0.12F, 0.11F) + roughness_level.x * roughness_level.x));
    return roughness_level.y * (colors * float3(0.25F + 0.75F * rise.x, glow.x, glow.y * rise.y));
}
