#pragma once

#include "metal/shaders/shared/hash.h"
#include "metal/shaders/shared/shader_types.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Glitch_offsets {
    packed_float2 block;
    packed_float2 shift;
    float jitter;
    float density;
    float tear;
    float tear_period;
    rasm_metal_seed_parameters seed;
} Glitch_offsets;

typedef struct Glitch_corruption {
    packed_float2 block;
    float density;
    float luma;
    float chroma;
    rasm_metal_seed_parameters seed;
} Glitch_corruption;
