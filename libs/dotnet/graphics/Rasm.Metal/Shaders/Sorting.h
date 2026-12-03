#pragma once

#include <ShaderTypes.h>

#include "Grading.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct SpansParameters {
    packed_float3 Axis;
    GradingStyleParameters Style;
    packed_float3 Luminance;
    float Low;
    float High;
    uint32_t Descending;
} SpansParameters;

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
inline auto span_key(const device SpansParameters& parameters, const float4 straight) -> float2 {
    const float3 hsy = to_hsy(straight.rgb, float3(parameters.Luminance), parameters.Style);
    const float3 axis = float3(parameters.Axis);
    const float metric = metal::dot(axis, hsy);
    const bool wrapped = parameters.Low > parameters.High;
    const bool member = straight.a > 0.0F && (wrapped ? metric >= parameters.Low || metric <= parameters.High : metric >= parameters.Low && metric <= parameters.High);
    const float key = metal::dot(axis, float3(wrapped && hsy.x < parameters.Low ? hsy.x + 1.0F : hsy.x, hsy.yz));
    return float2(parameters.Descending != 0U ? -key : key, member ? 1.0F : 0.0F);
}
#endif
