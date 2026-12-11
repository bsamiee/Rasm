#include "graphics/imaging/optics/edge_sources.h"
#include "graphics/shading/primitives.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

[[stitchable]] auto edge_source_hue(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 {
    const float value = metal::max3(color.r, color.g, color.b);
    const float range = value - metal::min3(color.r, color.g, color.b) + FLT_EPSILON;
    const float2 sector =
        metal::select(metal::select(float2(color.r - color.g, 4.0F), float2(color.b - color.r, 2.0F), bool2(color.g >= value)), float2(color.g - color.b, 0.0F), bool2(color.r >= value));
    const float phase = (sector.x / range + sector.y) / 3.0F;
    return float4(float2(metal::cospi(phase), metal::sinpi(phase)) * (0.5F * M_1_PI_F), 0.0F, color.a);
}

[[stitchable]] auto edge_source_saturation(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 {
    const float value = metal::max3(color.r, color.g, color.b);
    const float saturation = (value - metal::min3(color.r, color.g, color.b)) / (metal::abs(value) + FLT_EPSILON);
    return float4(float3(saturation), color.a);
}

[[stitchable]] auto edge_source_value(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 { return float4(float3(metal::max3(color.r, color.g, color.b)), color.a); }

[[stitchable]] auto edge_source_alpha(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 { return float4(float3(color.a), color.a); }

[[stitchable]] auto edge_source_luma(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return float4(float3(metal::dot(float3(parameters_of<Edge_source_luma_parameters>(step).luminance), color.rgb)), color.a);
}
