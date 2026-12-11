#pragma once

#include "graphics/shading/hash.h"
#include "graphics/shading/primitives.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Photon_noise_parameters {
    float shot;
    float read;
    packed_float4 mix;
    packed_float3 luminance;
    rasm_metal_seed_parameters seed;
} Photon_noise_parameters;

typedef struct Grain_parameters {
    rasm_metal_table_texture draws;
    packed_float4 mix;
    float bias;
    packed_float3 luminance;
    float shadows;
    float midtones;
    float highlights;
    packed_float2 slopes;
    float onset;
} Grain_parameters;
