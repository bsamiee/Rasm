#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <simd/vector_types.h>
#include <stdint.h>
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((flag_enum)) shader_clear_glass_flags : uint32_t {
    shader_clear_glass_flags_none = 0U,
    shader_clear_glass_flags_continuous = 1U << 0U,
} shader_clear_glass_flags;

typedef enum __attribute__((flag_enum)) shader_blur_flags : uint32_t {
    shader_blur_flags_none = 0U,
    shader_blur_flags_no_karis = 1U << 0U,
} shader_blur_flags;

typedef enum __attribute__((flag_enum)) shader_layer_effect_flags : uint32_t {
    shader_layer_effect_flags_none = 0U,
    shader_layer_effect_flags_drop_shadow = 1U << 0U,
    shader_layer_effect_flags_inner_shadow = 1U << 1U,
    shader_layer_effect_flags_outer_glow = 1U << 2U,
    shader_layer_effect_flags_inner_glow = 1U << 3U,
    shader_layer_effect_flags_stroke = 1U << 4U,
    shader_layer_effect_flags_bevel = 1U << 5U,
    shader_layer_effect_flags_satin = 1U << 6U,
} shader_layer_effect_flags;

typedef enum shader_stroke_position : uint32_t {
    shader_stroke_position_inside = 0U,
    shader_stroke_position_center = 1U,
    shader_stroke_position_outside = 2U,
} shader_stroke_position;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct shader_effect_uniforms {
    simd_float4 primary;
    simd_float4 secondary;
    simd_float4 params0;
    simd_float4 params1;
    simd_float4 params2;
    uint32_t flags;
    uint32_t mode;
    uint32_t seed;
    float time;
} shader_effect_uniforms;

typedef struct shader_clear_glass_uniforms {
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
    shader_clear_glass_flags flags;
    float specular_strength;
} shader_clear_glass_uniforms;

typedef struct shader_liquid_lens_uniforms {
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
    shader_clear_glass_flags flags;
} shader_liquid_lens_uniforms;

typedef struct shader_blur_uniforms {
    simd_float2 direction;
    float radius;
    float sigma;
    uint32_t tap_count;
    shader_blur_flags flags;
} shader_blur_uniforms;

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

typedef struct shader_layer_effect_uniforms {
    simd_float4 drop_shadow_color;
    simd_float4 inner_shadow_color;
    simd_float4 outer_glow_color;
    simd_float4 inner_glow_color;
    simd_float4 stroke_color;
    simd_float4 bevel_highlight_color;
    simd_float4 bevel_shadow_color;
    simd_float2 drop_shadow_offset;
    simd_float2 inner_shadow_offset;
    float drop_shadow_radius;
    float inner_shadow_radius;
    float outer_glow_radius;
    float inner_glow_radius;
    float stroke_width;
    float bevel_depth;
    shader_stroke_position stroke_position;
    shader_layer_effect_flags flags;
} shader_layer_effect_uniforms;

typedef struct shader_edt_uniforms {
    uint32_t width;
    uint32_t height;
    float alpha_threshold;
    uint32_t invert_mask;
} shader_edt_uniforms;

static_assert(sizeof(shader_clear_glass_flags) == 4U);
static_assert(sizeof(shader_blur_flags) == 4U);
static_assert(sizeof(shader_layer_effect_flags) == 4U);
static_assert(sizeof(shader_stroke_position) == 4U);
static_assert(sizeof(shader_effect_uniforms) == 96U && alignof(shader_effect_uniforms) == 16U);
static_assert(sizeof(shader_clear_glass_uniforms) == 96U && alignof(shader_clear_glass_uniforms) == 16U);
static_assert(sizeof(shader_liquid_lens_uniforms) == 96U && alignof(shader_liquid_lens_uniforms) == 16U);
static_assert(sizeof(shader_blur_uniforms) == 24U && alignof(shader_blur_uniforms) == 8U);
static_assert(sizeof(shader_particle_uniforms) == 48U && alignof(shader_particle_uniforms) == 16U);
static_assert(sizeof(shader_particle_state) == 48U && alignof(shader_particle_state) == 16U);
static_assert(sizeof(shader_reaction_diffusion_uniforms) == 24U && alignof(shader_reaction_diffusion_uniforms) == 4U);
static_assert(sizeof(shader_plasma_uniforms) == 32U && alignof(shader_plasma_uniforms) == 16U);
static_assert(sizeof(shader_layer_effect_uniforms) == 160U && alignof(shader_layer_effect_uniforms) == 16U);
static_assert(sizeof(shader_edt_uniforms) == 16U && alignof(shader_edt_uniforms) == 4U);
