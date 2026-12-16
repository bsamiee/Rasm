#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <simd/vector_types.h>
#include <stdint.h>
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum shader_image_pairing : uint32_t { shader_image_pairing_aligned, shader_image_pairing_covered, shader_image_pairing_authored } shader_image_pairing;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct shader_particle_uniforms {
    simd_float4 bounds;
    simd_float2 gravity;
    float delta_time;
    float damping;
    uint32_t seed;
} shader_particle_uniforms;

typedef struct shader_particle_state {
    simd_float4 position_velocity;
    float life;
    float size;
    uint32_t active;
    uint32_t seed;
} shader_particle_state;

typedef struct shader_image_placement {
    simd_float4 source;
    simd_float4 target;
} shader_image_placement;

typedef struct shader_ribbon_domain {
    simd_float4 minimum;
    simd_float4 extent;
} shader_ribbon_domain;

typedef struct shader_ribbon_style {
    simd_float4 viewport;
    simd_float4 root;
    simd_float4 tip;
} shader_ribbon_style;

static_assert(sizeof(shader_particle_uniforms) == 48U && alignof(shader_particle_uniforms) == 16U);
static_assert(sizeof(shader_particle_state) == 32U && alignof(shader_particle_state) == 16U);
static_assert(sizeof(shader_image_placement) == 32U && alignof(shader_image_placement) == 16U);
static_assert(sizeof(shader_ribbon_domain) == 32U && alignof(shader_ribbon_domain) == 16U);
static_assert(sizeof(shader_ribbon_style) == 48U && alignof(shader_ribbon_style) == 16U);
static_assert(sizeof(shader_image_pairing) == 4U && alignof(shader_image_pairing) == 4U);
