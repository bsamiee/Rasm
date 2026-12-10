#pragma once

#include "metal/shaders/shared/hash.h"
#include "metal/shaders/shared/noise.h"
#include "metal/shaders/shared/projections.h"
#include "metal/shaders/shared/shader_types.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Fog_layer {
    rasm_metal_projection_parameters lens;
    rasm_metal_noise_source_parameters noise;
    rasm_metal_packed_float3x2 frame;
    rasm_metal_seed_parameters seed;
    float start;
    float attenuation;
    float cutoff;
    float variation;
} Fog_layer;

typedef struct Starfield_layer {
    rasm_metal_noise_source_parameters stars;
    rasm_metal_noise_source_parameters glint;
    rasm_metal_noise_source_parameters nebula;
    rasm_metal_packed_float3x2 frame;
    rasm_metal_seed_parameters seed;
    uint32_t star_colors;
    float star_scale;
    float star_radius;
    float star_exposure;
    float twinkle;
    float twinkle_phase;
    float nebula_density;
    float nebula_exposure;
} Starfield_layer;
