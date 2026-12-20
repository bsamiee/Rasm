#pragma once

#include "../../shading/hash.h"
#include "../../shading/noise.h"
#include "../../shading/primitives.h"
#include "../../shading/projections.h"
#include "../../shading/stars.h"
#include "../../shading/varying.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Fog_layer {
    metal_varying_parameters density;
    metal_projection_parameters lens;
    metal_noise_source_parameters noise;
    metal_packed_float3x2 frame;
    metal_seed_parameters seed;
    float start;
    float extinction;
    float cutoff;
    float variation;
    float falloff;
    packed_float3 up;
    packed_float3 sun;
    float glow;
    float forward;
} Fog_layer;

typedef struct Starfield_layer {
    metal_star_parameters stars;
    metal_noise_source_parameters nebula;
    metal_packed_float3x2 frame;
    metal_packed_float3x2 within;
    uint32_t star_colors;
    float nebula_density;
    float nebula_gain;
    float dust;
    float dimming;
    float jitter;
    metal_noise_source_parameters dust_noise;
    metal_table_texture nebula_mask;
    metal_table_texture dust_mask;
    packed_float2 dust_band;
    packed_float3 extinction;
    float nebula_power;
    float nebula_alignment;
    float dust_alignment;
    packed_float2 variation;
    float spike_rotation;
    float spike_width;
} Starfield_layer;

static_assert(sizeof(Fog_layer) == 296U && alignof(Fog_layer) == 8U);
static_assert(__builtin_offsetof(Fog_layer, density) == 0U && __builtin_offsetof(Fog_layer, lens) == 16U);
static_assert(__builtin_offsetof(Fog_layer, variation) == 256U && __builtin_offsetof(Fog_layer, falloff) == 260U);
static_assert(sizeof(Starfield_layer) == 496U && alignof(Starfield_layer) == 8U);

