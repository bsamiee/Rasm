#pragma once

#include "../../shading/hash.h"
#include "../../shading/noise.h"
#include "../../shading/primitives.h"
#include "../../shading/projections.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Fog_layer {
    rasm_metal_projection_parameters lens;
    rasm_metal_noise_source_parameters noise;
    rasm_metal_packed_float3x2 frame;
    rasm_metal_seed_parameters seed;
    float start;
    float extinction;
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
    float star_frequency;
    float star_falloff;
    float star_gain;
    float twinkle;
    float twinkle_phase;
    float nebula_density;
    float nebula_gain;
} Starfield_layer;

static_assert(sizeof(Fog_layer) == 244U && alignof(Fog_layer) == 4U);
static_assert(sizeof(Starfield_layer) == 380U && alignof(Starfield_layer) == 4U);
