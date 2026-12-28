#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>

#include "graphics/shading/primitives.h"
#else
#include <simd/vector_types.h>
#include <stdint.h>
#endif

#include "graphics/shading/color/spaces.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { shader_particle_most_stages = 3, ribbon_lanes = 32U, ribbon_segments = ribbon_lanes - 3U };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum shader_image_pairing : uint32_t { shader_image_pairing_aligned, shader_image_pairing_covered, shader_image_pairing_authored } shader_image_pairing;

typedef enum shader_particle_emitter : uint32_t { shader_particle_emitter_box, shader_particle_emitter_ellipse, shader_particle_emitter_ring, shader_particle_emitter_point } shader_particle_emitter;

typedef enum shader_particle_occasion : uint32_t { shader_particle_occasion_death, shader_particle_occasion_flight } shader_particle_occasion;

typedef struct shader_particle_births {
    uint64_t count;
    uint32_t head;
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

typedef struct shader_image_particle {
    simd_float4 point;
    simd_float4 ink;
} shader_image_particle;

typedef struct shader_ribbon_sample {
    simd_float4 point;
    simd_float4 side;
} shader_ribbon_sample;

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

static_assert(sizeof(shader_particle_births) == 40U && alignof(shader_particle_births) == 8U);
static_assert(sizeof(shader_particle_system) == 128U && alignof(shader_particle_system) == 16U);
static_assert(sizeof(shader_particle_flight) == 96U && alignof(shader_particle_flight) == 8U);
static_assert(sizeof(shader_particle_state) == 32U && alignof(shader_particle_state) == 16U);
static_assert(sizeof(shader_particle_flock) == 32U && alignof(shader_particle_flock) == 8U);
static_assert(sizeof(shader_image_placement) == 32U && alignof(shader_image_placement) == 16U);
static_assert(sizeof(shader_image_particle_motion) == 28U && alignof(shader_image_particle_motion) == 4U);
static_assert(sizeof(shader_image_particle) == 32U && alignof(shader_image_particle) == 16U);
static_assert(sizeof(shader_ribbon_sample) == 32U && alignof(shader_ribbon_sample) == 16U);
static_assert(sizeof(shader_ribbon_domain) == 48U && alignof(shader_ribbon_domain) == 16U);
static_assert(sizeof(shader_ribbon_style) == 64U && alignof(shader_ribbon_style) == 16U);

#ifdef __METAL_VERSION__
template <typename Vector>
struct Particle_motion {
    Vector position;
    Vector velocity;

    auto after(const float interval, const Vector acceleration, const float drag, const Vector air = Vector(0.0F)) const -> Particle_motion {
        const float depth = drag * interval;
        const float decay = metal::exp(-depth);
        const float mean = shading::survival_integral(depth, decay);
        const float fall = depth < 0.05F ? metal::fma(depth, metal::fma(depth, 1.0F / 24.0F, -1.0F / 6.0F), 0.5F) : (1.0F - mean) / depth;
        const Vector impulse = acceleration * interval;
        const Vector drift = velocity * mean + air * (1.0F - mean) + impulse * fall;
        return {metal::fma(drift, interval, position), velocity * decay + air * shading::removed_share(depth, decay) + impulse * mean};
    }
};
#endif
