#pragma once

#include "../../shading/hash.h"
#include "../../shading/noise.h"
#include "../../shading/primitives.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Noise_layer {
    rasm_metal_noise_source_parameters noise;
    rasm_metal_noise_source_parameters warp_basis;
    rasm_metal_packed_float3x2 frame;
    rasm_metal_seed_parameters seed;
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

static_assert(sizeof(Noise_layer) == 212U && alignof(Noise_layer) == 4U);
