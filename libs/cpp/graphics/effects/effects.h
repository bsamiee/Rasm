#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <simd/vector_types.h>
#include <stdint.h>
#endif

// --- [MODELS] --------------------------------------------------------------------------

typedef struct shader_particle_uniforms {
    simd_float4 bounds;
    simd_float4 gravity;
    float delta_time;
    float damping;
    uint32_t particle_count;
    uint32_t seed;
} shader_particle_uniforms;

typedef struct shader_particle_state {
    simd_float4 position_velocity;
    simd_float4 color;
    float life;
    float size;
    uint32_t active;
    uint32_t seed;
} shader_particle_state;

typedef struct shader_reaction_diffusion_uniforms {
    float feed_rate;
    float kill_rate;
    float diffusion_a;
    float diffusion_b;
    float delta_time;
    float tint_shift;
} shader_reaction_diffusion_uniforms;

typedef struct shader_plasma_uniforms {
    simd_float4 bounds;
    float time;
    float frequency;
    float speed;
    float intensity;
} shader_plasma_uniforms;

static_assert(sizeof(shader_particle_uniforms) == 48U && alignof(shader_particle_uniforms) == 16U);
static_assert(sizeof(shader_particle_state) == 48U && alignof(shader_particle_state) == 16U);
static_assert(sizeof(shader_reaction_diffusion_uniforms) == 24U && alignof(shader_reaction_diffusion_uniforms) == 4U);
static_assert(sizeof(shader_plasma_uniforms) == 32U && alignof(shader_plasma_uniforms) == 16U);
