#pragma once

#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/spaces.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Gain_encode {
    packed_float3 minimum;
    packed_float3 maximum;
    packed_float3 gamma;
    packed_float3 standard_offset;
    packed_float3 alternate_offset;
    packed_float3 luminance;
} Gain_encode;

typedef struct Gain_decode {
    packed_float3 minimum;
    packed_float3 maximum;
    packed_float3 gamma;
    packed_float3 standard_offset;
    packed_float3 alternate_offset;
    float weight;
    uint32_t channels;
} Gain_decode;

static_assert(sizeof(Gain_encode) == 72U && alignof(Gain_encode) == 4U);
static_assert(sizeof(Gain_decode) == 68U && alignof(Gain_decode) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
static inline auto gain_encoded(const float4 standard, const float4 alternate, const Gain_encode map) -> float4 {
    const float3 weights(map.luminance);
    const auto exposure = [&](const float4 color, const float3 offset) {
        const float3 rgb = color.a > 0.0F ? unpremultiply(color).rgb : float3(0.0F);
        return metal::log2(metal::max((metal::any(weights != 0.0F) ? float3(metal::dot(rgb, weights)) : rgb) + offset, FLT_MIN));
    };
    const float3 log_gain = exposure(alternate, map.alternate_offset) - exposure(standard, map.standard_offset);
    const float3 minimum = map.minimum;
    return float4(metal::powr(metal::saturate(safe_div(log_gain - minimum, float3(map.maximum) - minimum)), float3(map.gamma)), 1.0F);
}

static inline auto gain_decoded(const float4 standard, const float4 stored, const Gain_decode map) -> float4 {
    const auto lit = [&] {
        const float3 code = unpremultiply(stored).rgb;
        const float3 gain = metal::powr(metal::saturate(map.channels == 1U ? float3(code.r) : code), 1.0F / float3(map.gamma));
        const float3 log_gain = metal::mix(float3(map.minimum), float3(map.maximum), gain);
        const float3 offset = metal::mix(float3(map.standard_offset), float3(map.alternate_offset), map.weight);
        const float coverage = association(standard.a);
        const float4 alternate(metal::fma(standard.rgb + coverage * float3(map.standard_offset), metal::exp2(map.weight * log_gain), -coverage * offset), standard.a);
        return metal::mix(standard, alternate, metal::saturate(stored.a));
    };
    return map.weight > 0.0F && standard.a > 0.0F ? lit() : standard;
}
#endif
