#pragma once

#include <metal_stdlib>

#include "graphics/shading/primitives.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr constant float material_sqrt_three = 1.7320508075688772F;

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto sky_coordinate(const float3 heading, const float3 sun) -> float2 {
    const float azimuth = metal::acos(metal::clamp(metal::dot(safe_normalize(heading.xz), safe_normalize(sun.xz)), -1.0F, 1.0F)) * M_1_PI_F;
    return float2(azimuth, 0.5F + 0.5F * metal::copysign(metal::fast::sqrt(metal::abs(heading.y)), heading.y));
}

static inline auto view_ray(const float2 uv, const float aspect, const float4 camera) -> float3 {
    const float3 forward = safe_normalize(camera.xyz);
    const float2 heading = float2(forward.z, -forward.x);
    const float2 across = metal::length_squared(heading) > 1e-6F ? safe_normalize(heading) : float2(1.0F, 0.0F);
    const float3 right = float3(across.x, 0.0F, across.y);
    const float3 vertical = metal::cross(forward, right);
    const float2 screen = (2.0F * uv - 1.0F) * float2(aspect, -1.0F) * camera.w;
    return safe_normalize(forward + screen.x * right + screen.y * vertical);
}
