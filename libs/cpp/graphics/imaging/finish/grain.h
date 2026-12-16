#pragma once

#include "../../shading/hash.h"
#include "../../shading/primitives.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Photon_noise_parameters {
    float shot;
    float read;
    packed_float4 mix;
    packed_float3 luminance;
    metal_seed_parameters seed;
} Photon_noise_parameters;

typedef struct Grain_parameters {
    metal_table_texture draws;
    packed_float4 mix;
    float bias;
    packed_float3 luminance;
    float shadows;
    float midtones;
    float highlights;
    packed_float2 slopes;
    float onset;
} Grain_parameters;

static_assert(sizeof(Photon_noise_parameters) == 48U && alignof(Photon_noise_parameters) == 4U);
static_assert(sizeof(Grain_parameters) == 64U && alignof(Grain_parameters) == 8U);
