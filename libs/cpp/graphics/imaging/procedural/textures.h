#pragma once

#include "../../shading/hash.h"
#include "../../shading/noise.h"
#include "../../shading/primitives.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Noise_layer {
    metal_noise_source_parameters noise;
    metal_noise_source_parameters warp_basis;
    metal_packed_float3x2 frame;
    metal_seed_parameters seed;
    uint32_t colors;
    float warp;
    uint32_t has_vortex_shape;
    int32_t arms;
    float twist;
    float radius;
    float tunnel;
    float turns;
    packed_float2 envelope_reciprocal;
    uint32_t has_extinction;
    float extinction;
} Noise_layer;

static_assert(sizeof(Noise_layer) == 292U && alignof(Noise_layer) == 4U);
static_assert(__builtin_offsetof(Noise_layer, warp_basis) == 104U && __builtin_offsetof(Noise_layer, frame) == 208U);
static_assert(__builtin_offsetof(Noise_layer, colors) == 244U && __builtin_offsetof(Noise_layer, envelope_reciprocal) == 276U);
