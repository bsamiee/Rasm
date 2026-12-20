#pragma once

#include "../../shading/optics.h"
#include "../../shading/primitives.h"

#ifdef __METAL_VERSION__
#include "../../shading/color.h"
#endif

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Deband {
    float radius;
    float threshold;
    float dither;
} Deband;

typedef struct Antialias {
    packed_float3 luminance;
    float threshold;
    uint32_t search;
    uint32_t encoded;
} Antialias;

typedef struct Gain_decode {
    packed_float3 minimum;
    packed_float3 maximum;
    packed_float3 gamma;
    packed_float3 standard_offset;
    packed_float3 alternate_offset;
    float weight;
    uint32_t channels;
} Gain_decode;

typedef struct Gain_encode {
    packed_float3 minimum;
    packed_float3 maximum;
    packed_float3 gamma;
    packed_float3 standard_offset;
    packed_float3 alternate_offset;
    packed_float3 luminance;
} Gain_encode;

typedef struct Light_leak {
    packed_float3 color;
    metal_light_leak_parameters light;
} Light_leak;

typedef struct Engraving {
    packed_float2 angles;
    float spacing;
    float bend;
    uint32_t relief;
} Engraving;

static_assert(sizeof(Deband) == 12U && alignof(Deband) == 4U);
static_assert(sizeof(Antialias) == 24U && alignof(Antialias) == 4U);
static_assert(sizeof(Gain_decode) == 68U && alignof(Gain_decode) == 4U);
static_assert(sizeof(Gain_encode) == 72U && alignof(Gain_encode) == 4U);
static_assert(sizeof(Light_leak) == 44U && alignof(Light_leak) == 4U);
static_assert(sizeof(Engraving) == 20U && alignof(Engraving) == 4U);

#ifdef __METAL_VERSION__
// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto gain_channels(const float3 gain, const uint32_t channels) -> float3 { return channels == 1U ? float3(gain.r) : gain; }

template <typename Tap>
static inline auto engraving_relief(const float2 point, const constant Engraving& settings, const Tap tap) -> float2 {
    const auto relief = [&] {
        const float4 sample = tap(point);
        const auto gradient = [&] {
            const float height = sample.r / translucency(sample.a);
            const auto height_at = [&](const float2 at) {
                const float4 neighbor = tap(at);
                return metal::mix(height, neighbor.r / translucency(neighbor.a), metal::saturate(neighbor.a));
            };
            return 0.5F * metal::saturate(sample.a) * central_difference(height_at, point, 1.0F);
        };
        const auto normal = [&] { return metal::fma(sample.rg, float2(2.0F), float2(-metal::saturate(sample.a))); };
        return sample.a > 0.0F ? settings.relief == 1U ? gradient() : normal() : float2(0.0F);
    };
    return settings.bend != 0.0F && settings.relief != 0U ? relief() : float2(0.0F);
}
#endif
