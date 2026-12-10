#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <simd/vector_types.h>
#include <stdint.h>
#endif

// --- [TYPES] ---------------------------------------------------------------------------

#pragma clang assume_nonnull begin

typedef enum rasm_vector_fill_rule : uint32_t {
    rasm_vector_fill_rule_non_zero = 0,
    rasm_vector_fill_rule_even_odd = 1,
} rasm_vector_fill_rule;

typedef enum __attribute__((flag_enum)) rasm_clear_glass_flags : uint32_t {
    rasm_clear_glass_flag_none = 0U,
    rasm_clear_glass_flag_continuous = 1U << 0U,
} rasm_clear_glass_flags;

typedef enum __attribute__((flag_enum)) rasm_blur_flags : uint32_t {
    rasm_blur_flag_none = 0U,
    rasm_blur_flag_no_karis = 1U << 0U,
} rasm_blur_flags;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_clear_glass_uniforms {
    simd_float4 bounds;
    simd_float4 corner_radii;
    simd_float4 tint_color;
    simd_float4 rim_color;
    float feather;
    float bend;
    float dispersion;
    float frost;
    float rim_width;
    float refractive_index;
    uint32_t flags;
    float specular_strength;
} rasm_clear_glass_uniforms;

typedef struct rasm_liquid_lens_uniforms {
    simd_float4 bounds;
    simd_float4 tint_color;
    simd_float4 rim_color;
    simd_float2 center;
    simd_float2 extent;
    float corner_radius;
    float thickness;
    float refractive_index;
    float dispersion;
    float fresnel_strength;
    float band_angle;
    float band_width;
    uint32_t flags;
} rasm_liquid_lens_uniforms;

typedef struct rasm_vector_tile_uniforms {
    simd_float4 background_color;
    uint32_t viewport_width;
    uint32_t viewport_height;
    uint32_t tile_size;
    uint32_t primitive_count;
} rasm_vector_tile_uniforms;

typedef struct rasm_vector_primitive {
    simd_float4 bounds;
    simd_float4 fill_color;
    simd_float4 stroke_color;
    uint32_t point_offset;
    uint32_t point_count;
    float stroke_width;
    rasm_vector_fill_rule fill_rule;
} rasm_vector_primitive;

typedef struct rasm_vector_tile_bin {
    uint32_t offset;
    uint32_t count;
} rasm_vector_tile_bin;

typedef struct rasm_blur_uniforms {
    simd_float2 direction;
    float radius;
    float sigma;
    uint32_t tap_count;
    rasm_blur_flags flags;
} rasm_blur_uniforms;

typedef struct rasm_particle_uniforms {
    simd_float4 bounds;
    simd_float4 gravity;
    float delta_time;
    float damping;
    uint32_t particle_count;
    uint32_t seed;
} rasm_particle_uniforms;

typedef struct rasm_particle_state {
    simd_float4 position_velocity;
    simd_float4 color;
    float life;
    float size;
    uint32_t active;
    uint32_t seed;
} rasm_particle_state;

typedef struct rasm_reaction_diffusion_uniforms {
    float feed_rate;
    float kill_rate;
    float diffusion_a;
    float diffusion_b;
    float delta_time;
    float tint_shift;
} rasm_reaction_diffusion_uniforms;

typedef struct rasm_plasma_uniforms {
    simd_float4 bounds;
    float time;
    float frequency;
    float speed;
    float intensity;
} rasm_plasma_uniforms;

#ifdef __cplusplus
static_assert(sizeof(rasm_clear_glass_uniforms) == 96U, "rasm_clear_glass_uniforms size");
static_assert(__builtin_offsetof(rasm_clear_glass_uniforms, feather) == 64U, "rasm_clear_glass_uniforms feather offset");
static_assert(sizeof(rasm_liquid_lens_uniforms) == 96U, "rasm_liquid_lens_uniforms size");
static_assert(__builtin_offsetof(rasm_liquid_lens_uniforms, corner_radius) == 64U, "rasm_liquid_lens_uniforms corner_radius offset");
static_assert(sizeof(rasm_vector_tile_uniforms) == 32U, "rasm_vector_tile_uniforms size");
static_assert(sizeof(rasm_vector_primitive) == 64U, "rasm_vector_primitive size");
static_assert(sizeof(rasm_vector_tile_bin) == 8U, "rasm_vector_tile_bin size");
static_assert(sizeof(rasm_blur_uniforms) == 24U, "rasm_blur_uniforms size");
static_assert(sizeof(rasm_particle_uniforms) == 48U, "rasm_particle_uniforms size");
static_assert(sizeof(rasm_particle_state) == 48U, "rasm_particle_state size");
static_assert(sizeof(rasm_reaction_diffusion_uniforms) == 24U, "rasm_reaction_diffusion_uniforms size");
static_assert(sizeof(rasm_plasma_uniforms) == 32U, "rasm_plasma_uniforms size");
#endif

#pragma clang assume_nonnull end
