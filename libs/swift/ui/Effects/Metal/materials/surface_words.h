#pragma once

#include <metal_stdlib>

#include "graphics/shading/primitives.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr constant float material_sqrt_three = 1.7320508075688772F;

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto view_ray(const float2 uv, const float aspect, const float4 camera) -> float3 {
    const float3 forward = safe_normalize(camera.xyz);
    const float2 heading = float2(forward.z, -forward.x);
    const float2 across = metal::length_squared(heading) > 1e-6F ? safe_normalize(heading) : float2(1.0F, 0.0F);
    const float3 right = float3(across.x, 0.0F, across.y);
    const float3 vertical = metal::cross(forward, right);
    const float2 screen = (2.0F * uv - 1.0F) * float2(aspect, -1.0F) * camera.w;
    return safe_normalize(forward + screen.x * right + screen.y * vertical);
}

static inline auto studio_environment(
    const float3 bearing, const float2 roughness_level, const metal::float3x3 colors = metal::float3x3(float3(0.39F, 0.47F, 0.59F), float3(0.56F, 0.42F, 0.30F), float3(0.85F))) -> float3 {
    const float width = roughness_level.x * roughness_level.x;
    const float sky = 0.25F + 0.75F * metal::smoothstep(-0.75F, 0.75F, bearing.y);
    const float edge = metal::fast::exp(-metal::abs(bearing.y + 0.18F) / (0.12F + width));
    const float strip = metal::fast::exp(-metal::abs(bearing.x + 0.37F) / (0.11F + width)) * metal::smoothstep(-0.45F, 0.3F, bearing.y);
    return roughness_level.y * (colors * float3(sky, edge, strip));
}
