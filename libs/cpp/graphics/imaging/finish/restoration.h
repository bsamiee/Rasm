#pragma once

#include "../../shading/optics.h"
#include "../../shading/primitives.h"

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
