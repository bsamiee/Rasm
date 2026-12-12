#pragma once

#include "graphics/shading/primitives.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Edge_source_luma_parameters {
    packed_float3 luminance;
} Edge_source_luma_parameters;

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
inline auto edge_source_hue_applied(const float4 color) -> float4 {
    const float value = metal::max3(color.r, color.g, color.b);
    const float range = value - metal::min3(color.r, color.g, color.b) + FLT_EPSILON;
    const float2 sector =
        metal::select(metal::select(float2(color.r - color.g, 4.0F), float2(color.b - color.r, 2.0F), bool2(color.g >= value)), float2(color.g - color.b, 0.0F), bool2(color.r >= value));
    const float phase = (sector.x / range + sector.y) / 3.0F;
    return float4(float2(metal::cospi(phase), metal::sinpi(phase)) * (0.5F * M_1_PI_F), 0.0F, color.a);
}

inline auto edge_source_saturation_applied(const float4 color) -> float4 {
    const float value = metal::max3(color.r, color.g, color.b);
    const float saturation = (value - metal::min3(color.r, color.g, color.b)) / (metal::abs(value) + FLT_EPSILON);
    return float4(float3(saturation), color.a);
}

inline auto edge_source_value_applied(const float4 color) -> float4 { return float4(float3(metal::max3(color.r, color.g, color.b)), color.a); }

inline auto edge_source_alpha_applied(const float4 color) -> float4 { return float4(float3(color.a), color.a); }

inline auto edge_source_luma_applied(const float4 color, const float3 luminance) -> float4 { return float4(float3(metal::dot(luminance, color.rgb)), color.a); }
#endif
