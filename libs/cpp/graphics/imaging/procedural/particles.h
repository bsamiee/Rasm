#pragma once

#include "graphics/imaging/camera/aperture.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/fields/scatter.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { particle_most_candidates = 1U << 14U, particle_most_nodes = 64, particle_field_planes = 6 };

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
    uint32_t color_count;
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

static_assert(sizeof(Particle_layer) == 728U && alignof(Particle_layer) == 8U);
static_assert(sizeof(Dust_field) == 736U && alignof(Dust_field) == 8U);
static_assert(__builtin_offsetof(Particle_layer, elements) == 256U && __builtin_offsetof(Particle_layer, scene) == 560U);
static_assert(__builtin_offsetof(Particle_layer, disc) == 568U && __builtin_offsetof(Particle_layer, velocity) == 592U);
static_assert(__builtin_offsetof(Particle_layer, emitter) == 688U && __builtin_offsetof(Particle_layer, gravity) == 720U);
static_assert(__builtin_offsetof(Dust_field, width) == sizeof(Particle_layer));
