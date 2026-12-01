#pragma once

#include <Grading.h>
#include <ShaderTypes.h>

// --- [MODELS] --------------------------------------------------------------------------

typedef struct SpansTerms {
    packed_float3 Axis;
    GradingStyleTerms Style;
    packed_float3 Luminance;
    float Low;
    float High;
    uint32_t Descending;
} SpansTerms;

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
inline auto span_key(const device SpansTerms& terms, const float4 straight) -> float2 {
    const float3 hsy = to_hsy(straight.rgb, float3(terms.Luminance), terms.Style);
    const float3 axis = float3(terms.Axis);
    const float metric = metal::dot(axis, hsy);
    const bool wrapped = terms.Low > terms.High;
    const bool member = straight.a > 0.0f && (wrapped ? metric >= terms.Low || metric <= terms.High : metric >= terms.Low && metric <= terms.High);
    const float key = metal::dot(axis, float3(wrapped && hsy.x < terms.Low ? hsy.x + 1.0f : hsy.x, hsy.yz));
    return float2(terms.Descending != 0u ? -key : key, member ? 1.0f : 0.0f);
}
#endif
