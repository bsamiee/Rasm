#pragma once

#include "../../shading/aperture.h"
#include "../../shading/noise.h"
#include "../../shading/primitives.h"
#include "../../shading/scatter.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Particle_layer {
    rasm_metal_noise_source_parameters wind;
    rasm_metal_noise_source_parameters glint;
    rasm_metal_scatter_parameters elements;
    rasm_metal_table_texture scene;
    rasm_metal_iris_parameters disc;
    packed_float2 velocity;
    float softness;
    float shutter;
    float depth;
    float focal;
    float defocus;
    float turbulence;
    float eddy;
    float evolution;
    float radiance;
    float incandescence;
    float fade;
    float fringe;
    float twinkle;
    float twinkle_rate;
    float nearest;
    float haze;
    float cooling;
    uint32_t band;
    uint32_t covering;
    uint32_t colors_count;
    uint32_t coating_count;
    uint32_t glow_count;
} Particle_layer;

typedef struct Dust_field {
    Particle_layer particles;
    uint32_t width;
    uint32_t height;
} Dust_field;

static_assert(sizeof(Particle_layer) == 456U && alignof(Particle_layer) == 8U);
static_assert(sizeof(Dust_field) == 464U && alignof(Dust_field) == 8U);
