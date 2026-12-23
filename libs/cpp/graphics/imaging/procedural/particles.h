#pragma once

#include "../../shading/aperture.h"
#include "../../shading/noise.h"
#include "../../shading/primitives.h"
#include "../../shading/scatter.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Particle_layer {
    metal_noise_source_parameters wind;
    metal_noise_source_parameters glint;
    metal_scatter_parameters elements;
    metal_table_texture scene;
    metal_iris_parameters disc;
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
    packed_float4 emitter;
    float launch;
    float rim;
    float cat_eye;
    float drop_range;
    float gravity;
    uint32_t reserved;
} Particle_layer;

typedef struct Dust_field {
    Particle_layer particles;
    uint32_t width;
    uint32_t height;
} Dust_field;

static_assert(sizeof(Particle_layer) == 496U && alignof(Particle_layer) == 8U);
static_assert(sizeof(Dust_field) == 504U && alignof(Dust_field) == 8U);
static_assert(__builtin_offsetof(Particle_layer, elements) == 208U && __builtin_offsetof(Particle_layer, scene) == 328U);
static_assert(__builtin_offsetof(Particle_layer, disc) == 336U && __builtin_offsetof(Particle_layer, velocity) == 360U);
static_assert(__builtin_offsetof(Particle_layer, emitter) == 456U && __builtin_offsetof(Particle_layer, gravity) == 488U);
static_assert(__builtin_offsetof(Dust_field, width) == sizeof(Particle_layer));
