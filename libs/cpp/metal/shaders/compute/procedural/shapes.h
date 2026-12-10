#pragma once

#include "metal/shaders/shared/hash.h"
#include "metal/shaders/shared/noise.h"
#include "metal/shaders/shared/shader_types.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum Bolt_limit {
    bolt_limit_forks = 3,
    bolt_limit_levels = 5,
} Bolt_limit;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Bolt_path {
    float length;
    float thickness;
    float displacement;
    float reach;
    float spread;
    float taper;
    float clock;
    int32_t depth;
    rasm_metal_seed_parameters seed;
} Bolt_path;

typedef struct Bolt_field {
    rasm_metal_packed_float3x2 frame;
} Bolt_field;

typedef struct Shape_layer {
    rasm_metal_packed_float3x2 frame;
    rasm_metal_noise_source_parameters gate;
    rasm_metal_seed_parameters seed;
    float band;
    float outline_offset;
    float outline_width;
    float roughness;
    uint32_t inverted;
} Shape_layer;
