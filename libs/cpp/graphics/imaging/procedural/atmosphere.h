#pragma once

#include "../../shading/hash.h"
#include "../../shading/noise.h"
#include "../../shading/primitives.h"
#include "../../shading/projections.h"
#include "../../shading/stars.h"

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
    rasm_metal_star_parameters stars;
    rasm_metal_noise_source_parameters nebula;
    rasm_metal_packed_float3x2 frame;
    rasm_metal_packed_float3x2 within;
    uint32_t star_colors;
    float nebula_density;
    float nebula_gain;
    float dust;
    float dimming;
    uint32_t reserved;
} Starfield_layer;

static_assert(sizeof(Fog_layer) == 244U && alignof(Fog_layer) == 4U);
static_assert(sizeof(Starfield_layer) == 328U && alignof(Starfield_layer) == 8U);
