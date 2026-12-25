#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <simd/vector_types.h>
#include <stdint.h>
#endif

#include "../shading/color.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { shader_key_block_stages = 10 };

enum { shader_particle_most_stages = 3 };

enum { shader_particle_most_neighbors = 32 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum shader_image_pairing : uint32_t { shader_image_pairing_aligned, shader_image_pairing_covered, shader_image_pairing_authored } shader_image_pairing;

typedef enum shader_particle_emitter : uint32_t { shader_particle_emitter_box, shader_particle_emitter_ellipse, shader_particle_emitter_ring, shader_particle_emitter_point } shader_particle_emitter;

typedef enum shader_particle_occasion : uint32_t { shader_particle_occasion_death, shader_particle_occasion_flight } shader_particle_occasion;

typedef struct shader_key_step {
    uint32_t stage;
    uint32_t step;
    uint32_t direction_mask;
} shader_key_step;

typedef struct shader_particle_births {
    uint32_t count;
    uint32_t per_burst;
    float newest_age;
    float interval;
    float on;
    float off;
    float rest;
} shader_particle_births;

typedef struct shader_particle_system {
    simd_float4 emitter;
    simd_float4 reflection;
    simd_float2 bounds;
    simd_float2 center;
    float pull;
    float swirl;
    float core;
    float curl_strength;
    float curl_scale;
    float delta_time;
    uint32_t primaries;
    uint32_t seed;
    shader_particle_emitter shape;
    shader_particle_births births;
} shader_particle_system;

typedef struct shader_particle_flight {
    simd_float2 lifetime;
    simd_float2 speed;
    simd_float2 radius;
    simd_float2 gravity;
    float heading;
    float spread;
    float drag;
    float growth;
    float fade_start;
    float opacity;
    float softness;
    float stretch;
    float tumble;
    float aspect;
    uint32_t first;
    uint32_t slots;
    uint32_t first_ramp;
    uint32_t ramps;
    shader_particle_occasion occasion;
    uint32_t faces_motion;
} shader_particle_flight;

typedef struct shader_particle_state {
    simd_float4 position_velocity;
    float life;
    float size;
    uint32_t number;
    uint32_t strain;
} shader_particle_state;

typedef struct shader_particle_flock {
    float radius;
    float separation;
    float alignment;
    float cohesion;
    simd_uint2 grid;
    float cell_size;
    float softening;
} shader_particle_flock;

typedef struct shader_image_placement {
    simd_float4 source;
    simd_float4 target;
} shader_image_placement;

typedef struct shader_image_particle_motion {
    float progress;
    float excursion;
    float radius;
    float shrink;
    float turbulence_scale;
    uint32_t slots;
    uint32_t seed;
} shader_image_particle_motion;

typedef struct shader_ribbon_domain {
    simd_float4 minimum;
    simd_float4 extent;
    simd_float2 viewport;
    metal_display_encoding encoding;
} shader_ribbon_domain;

typedef struct shader_ribbon_style {
    simd_float4 viewport;
    simd_float4 root;
    simd_float4 tip;
    float softness;
} shader_ribbon_style;

static_assert(sizeof(shader_particle_births) == 28U && alignof(shader_particle_births) == 4U);
static_assert(sizeof(shader_particle_system) == 112U && alignof(shader_particle_system) == 16U);
static_assert(sizeof(shader_particle_flight) == 96U && alignof(shader_particle_flight) == 8U);
static_assert(sizeof(shader_particle_state) == 32U && alignof(shader_particle_state) == 16U);
static_assert(sizeof(shader_particle_flock) == 32U && alignof(shader_particle_flock) == 8U);
static_assert(sizeof(shader_image_placement) == 32U && alignof(shader_image_placement) == 16U);
static_assert(sizeof(shader_image_particle_motion) == 28U && alignof(shader_image_particle_motion) == 4U);
static_assert(sizeof(shader_ribbon_domain) == 48U && alignof(shader_ribbon_domain) == 16U);
static_assert(sizeof(shader_ribbon_style) == 64U && alignof(shader_ribbon_style) == 16U);
