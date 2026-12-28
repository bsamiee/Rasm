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
static inline auto gain_channels(const float3 gain, const uint32_t channels) -> float3 { return channels == 1U ? float3(gain.r) : gain; }

template <typename Signal>
static inline auto gain_encoded(const float4 standard, const float4 alternate, const Gain_encode map, const Signal signal) -> float4 {
    const auto exposure = [&](const float4 color, const float3 offset) {
        const float3 rgb = color.a > 0.0F ? unpremultiply_translucent(color).rgb : float3(0.0F);
        return metal::log2(metal::max(signal(rgb) + offset, FLT_MIN));
    };
    const float3 log_gain = exposure(alternate, map.alternate_offset) - exposure(standard, map.standard_offset);
    const float3 minimum = map.minimum;
    return float4(metal::powr(metal::saturate(safe_div(log_gain - minimum, float3(map.maximum) - minimum)), float3(map.gamma)), 1.0F);
}

static inline auto gain_applied(const float4 standard, const float3 gain, const Gain_decode record) -> float4 {
    const auto applied = [&] {
        const float3 log_gain = metal::mix(float3(record.minimum), float3(record.maximum), metal::powr(metal::saturate(gain), 1.0F / float3(record.gamma)));
        const float3 offset = metal::mix(float3(record.standard_offset), float3(record.alternate_offset), record.weight);
        const float coverage = translucency(standard.a);
        return float4(metal::fma(standard.rgb + coverage * float3(record.standard_offset), metal::exp2(record.weight * log_gain), -coverage * offset), standard.a);
    };
    return record.weight > 0.0F && standard.a > 0.0F ? applied() : standard;
}
#endif
