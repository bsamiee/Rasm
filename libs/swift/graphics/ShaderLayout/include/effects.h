#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#if !defined(__cplusplus) && __STDC_VERSION__ < 202311L
#include <assert.h>
#include <stdalign.h>
#endif
#include <simd/vector_types.h>
#include <stdint.h>
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((flag_enum)) rasm_clear_glass_flags : uint32_t {
    rasm_clear_glass_flags_none = 0U,
    rasm_clear_glass_flags_continuous = 1U << 0U,
} rasm_clear_glass_flags;

typedef enum __attribute__((flag_enum)) rasm_blur_flags : uint32_t {
    rasm_blur_flags_none = 0U,
    rasm_blur_flags_no_karis = 1U << 0U,
} rasm_blur_flags;

typedef enum __attribute__((flag_enum)) rasm_layer_effect_flags : uint32_t {
    rasm_layer_effect_flags_none = 0U,
    rasm_layer_effect_flags_drop_shadow = 1U << 0U,
    rasm_layer_effect_flags_inner_shadow = 1U << 1U,
    rasm_layer_effect_flags_outer_glow = 1U << 2U,
    rasm_layer_effect_flags_inner_glow = 1U << 3U,
    rasm_layer_effect_flags_stroke = 1U << 4U,
    rasm_layer_effect_flags_bevel = 1U << 5U,
    rasm_layer_effect_flags_satin = 1U << 6U,
} rasm_layer_effect_flags;

typedef enum rasm_stroke_position : uint32_t {
    rasm_stroke_position_inside = 0U,
    rasm_stroke_position_center = 1U,
    rasm_stroke_position_outside = 2U,
} rasm_stroke_position;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_effect_uniforms {
    simd_float4 primary;
    simd_float4 secondary;
    simd_float4 params0;
    simd_float4 params1;
    simd_float4 params2;
    uint32_t flags;
    uint32_t mode;
    uint32_t seed;
    float time;
} rasm_effect_uniforms;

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
    rasm_clear_glass_flags flags;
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
    rasm_clear_glass_flags flags;
} rasm_liquid_lens_uniforms;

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

typedef struct rasm_layer_effect_uniforms {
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
    rasm_stroke_position stroke_position;
    rasm_layer_effect_flags flags;
} rasm_layer_effect_uniforms;

typedef struct rasm_edt_uniforms {
    uint32_t width;
    uint32_t height;
    float alpha_threshold;
    uint32_t invert_mask;
} rasm_edt_uniforms;

static_assert(sizeof(rasm_clear_glass_flags) == 4U, "sizeof(rasm_clear_glass_flags) == 4U");

static_assert(sizeof(rasm_blur_flags) == 4U, "sizeof(rasm_blur_flags) == 4U");

static_assert(sizeof(rasm_layer_effect_flags) == 4U, "sizeof(rasm_layer_effect_flags) == 4U");

static_assert(sizeof(rasm_stroke_position) == 4U, "sizeof(rasm_stroke_position) == 4U");

static_assert(sizeof(rasm_effect_uniforms) == 96U, "sizeof(rasm_effect_uniforms) == 96U");
static_assert(alignof(rasm_effect_uniforms) == 16U, "alignof(rasm_effect_uniforms) == 16U");
static_assert(__builtin_offsetof(rasm_effect_uniforms, primary) == 0U, "__builtin_offsetof(rasm_effect_uniforms, primary) == 0U");
static_assert(__builtin_offsetof(rasm_effect_uniforms, secondary) == 16U, "__builtin_offsetof(rasm_effect_uniforms, secondary) == 16U");
static_assert(__builtin_offsetof(rasm_effect_uniforms, params0) == 32U, "__builtin_offsetof(rasm_effect_uniforms, params0) == 32U");
static_assert(__builtin_offsetof(rasm_effect_uniforms, params1) == 48U, "__builtin_offsetof(rasm_effect_uniforms, params1) == 48U");
static_assert(__builtin_offsetof(rasm_effect_uniforms, params2) == 64U, "__builtin_offsetof(rasm_effect_uniforms, params2) == 64U");
static_assert(__builtin_offsetof(rasm_effect_uniforms, flags) == 80U, "__builtin_offsetof(rasm_effect_uniforms, flags) == 80U");
static_assert(__builtin_offsetof(rasm_effect_uniforms, mode) == 84U, "__builtin_offsetof(rasm_effect_uniforms, mode) == 84U");
static_assert(__builtin_offsetof(rasm_effect_uniforms, seed) == 88U, "__builtin_offsetof(rasm_effect_uniforms, seed) == 88U");
static_assert(__builtin_offsetof(rasm_effect_uniforms, time) == 92U, "__builtin_offsetof(rasm_effect_uniforms, time) == 92U");

static_assert(sizeof(rasm_clear_glass_uniforms) == 96U, "sizeof(rasm_clear_glass_uniforms) == 96U");
static_assert(alignof(rasm_clear_glass_uniforms) == 16U, "alignof(rasm_clear_glass_uniforms) == 16U");
static_assert(__builtin_offsetof(rasm_clear_glass_uniforms, bounds) == 0U, "__builtin_offsetof(rasm_clear_glass_uniforms, bounds) == 0U");
static_assert(__builtin_offsetof(rasm_clear_glass_uniforms, corner_radii) == 16U, "__builtin_offsetof(rasm_clear_glass_uniforms, corner_radii) == 16U");
static_assert(__builtin_offsetof(rasm_clear_glass_uniforms, tint_color) == 32U, "__builtin_offsetof(rasm_clear_glass_uniforms, tint_color) == 32U");
static_assert(__builtin_offsetof(rasm_clear_glass_uniforms, rim_color) == 48U, "__builtin_offsetof(rasm_clear_glass_uniforms, rim_color) == 48U");
static_assert(__builtin_offsetof(rasm_clear_glass_uniforms, feather) == 64U, "__builtin_offsetof(rasm_clear_glass_uniforms, feather) == 64U");
static_assert(__builtin_offsetof(rasm_clear_glass_uniforms, bend) == 68U, "__builtin_offsetof(rasm_clear_glass_uniforms, bend) == 68U");
static_assert(__builtin_offsetof(rasm_clear_glass_uniforms, dispersion) == 72U, "__builtin_offsetof(rasm_clear_glass_uniforms, dispersion) == 72U");
static_assert(__builtin_offsetof(rasm_clear_glass_uniforms, frost) == 76U, "__builtin_offsetof(rasm_clear_glass_uniforms, frost) == 76U");
static_assert(__builtin_offsetof(rasm_clear_glass_uniforms, rim_width) == 80U, "__builtin_offsetof(rasm_clear_glass_uniforms, rim_width) == 80U");
static_assert(__builtin_offsetof(rasm_clear_glass_uniforms, refractive_index) == 84U, "__builtin_offsetof(rasm_clear_glass_uniforms, refractive_index) == 84U");
static_assert(__builtin_offsetof(rasm_clear_glass_uniforms, flags) == 88U, "__builtin_offsetof(rasm_clear_glass_uniforms, flags) == 88U");
static_assert(__builtin_offsetof(rasm_clear_glass_uniforms, specular_strength) == 92U, "__builtin_offsetof(rasm_clear_glass_uniforms, specular_strength) == 92U");

static_assert(sizeof(rasm_liquid_lens_uniforms) == 96U, "sizeof(rasm_liquid_lens_uniforms) == 96U");
static_assert(alignof(rasm_liquid_lens_uniforms) == 16U, "alignof(rasm_liquid_lens_uniforms) == 16U");
static_assert(__builtin_offsetof(rasm_liquid_lens_uniforms, bounds) == 0U, "__builtin_offsetof(rasm_liquid_lens_uniforms, bounds) == 0U");
static_assert(__builtin_offsetof(rasm_liquid_lens_uniforms, tint_color) == 16U, "__builtin_offsetof(rasm_liquid_lens_uniforms, tint_color) == 16U");
static_assert(__builtin_offsetof(rasm_liquid_lens_uniforms, rim_color) == 32U, "__builtin_offsetof(rasm_liquid_lens_uniforms, rim_color) == 32U");
static_assert(__builtin_offsetof(rasm_liquid_lens_uniforms, center) == 48U, "__builtin_offsetof(rasm_liquid_lens_uniforms, center) == 48U");
static_assert(__builtin_offsetof(rasm_liquid_lens_uniforms, extent) == 56U, "__builtin_offsetof(rasm_liquid_lens_uniforms, extent) == 56U");
static_assert(__builtin_offsetof(rasm_liquid_lens_uniforms, corner_radius) == 64U, "__builtin_offsetof(rasm_liquid_lens_uniforms, corner_radius) == 64U");
static_assert(__builtin_offsetof(rasm_liquid_lens_uniforms, thickness) == 68U, "__builtin_offsetof(rasm_liquid_lens_uniforms, thickness) == 68U");
static_assert(__builtin_offsetof(rasm_liquid_lens_uniforms, refractive_index) == 72U, "__builtin_offsetof(rasm_liquid_lens_uniforms, refractive_index) == 72U");
static_assert(__builtin_offsetof(rasm_liquid_lens_uniforms, dispersion) == 76U, "__builtin_offsetof(rasm_liquid_lens_uniforms, dispersion) == 76U");
static_assert(__builtin_offsetof(rasm_liquid_lens_uniforms, fresnel_strength) == 80U, "__builtin_offsetof(rasm_liquid_lens_uniforms, fresnel_strength) == 80U");
static_assert(__builtin_offsetof(rasm_liquid_lens_uniforms, band_angle) == 84U, "__builtin_offsetof(rasm_liquid_lens_uniforms, band_angle) == 84U");
static_assert(__builtin_offsetof(rasm_liquid_lens_uniforms, band_width) == 88U, "__builtin_offsetof(rasm_liquid_lens_uniforms, band_width) == 88U");
static_assert(__builtin_offsetof(rasm_liquid_lens_uniforms, flags) == 92U, "__builtin_offsetof(rasm_liquid_lens_uniforms, flags) == 92U");

static_assert(sizeof(rasm_blur_uniforms) == 24U, "sizeof(rasm_blur_uniforms) == 24U");
static_assert(alignof(rasm_blur_uniforms) == 8U, "alignof(rasm_blur_uniforms) == 8U");
static_assert(__builtin_offsetof(rasm_blur_uniforms, direction) == 0U, "__builtin_offsetof(rasm_blur_uniforms, direction) == 0U");
static_assert(__builtin_offsetof(rasm_blur_uniforms, radius) == 8U, "__builtin_offsetof(rasm_blur_uniforms, radius) == 8U");
static_assert(__builtin_offsetof(rasm_blur_uniforms, sigma) == 12U, "__builtin_offsetof(rasm_blur_uniforms, sigma) == 12U");
static_assert(__builtin_offsetof(rasm_blur_uniforms, tap_count) == 16U, "__builtin_offsetof(rasm_blur_uniforms, tap_count) == 16U");
static_assert(__builtin_offsetof(rasm_blur_uniforms, flags) == 20U, "__builtin_offsetof(rasm_blur_uniforms, flags) == 20U");

static_assert(sizeof(rasm_particle_uniforms) == 48U, "sizeof(rasm_particle_uniforms) == 48U");
static_assert(alignof(rasm_particle_uniforms) == 16U, "alignof(rasm_particle_uniforms) == 16U");
static_assert(__builtin_offsetof(rasm_particle_uniforms, bounds) == 0U, "__builtin_offsetof(rasm_particle_uniforms, bounds) == 0U");
static_assert(__builtin_offsetof(rasm_particle_uniforms, gravity) == 16U, "__builtin_offsetof(rasm_particle_uniforms, gravity) == 16U");
static_assert(__builtin_offsetof(rasm_particle_uniforms, delta_time) == 32U, "__builtin_offsetof(rasm_particle_uniforms, delta_time) == 32U");
static_assert(__builtin_offsetof(rasm_particle_uniforms, damping) == 36U, "__builtin_offsetof(rasm_particle_uniforms, damping) == 36U");
static_assert(__builtin_offsetof(rasm_particle_uniforms, particle_count) == 40U, "__builtin_offsetof(rasm_particle_uniforms, particle_count) == 40U");
static_assert(__builtin_offsetof(rasm_particle_uniforms, seed) == 44U, "__builtin_offsetof(rasm_particle_uniforms, seed) == 44U");

static_assert(sizeof(rasm_particle_state) == 48U, "sizeof(rasm_particle_state) == 48U");
static_assert(alignof(rasm_particle_state) == 16U, "alignof(rasm_particle_state) == 16U");
static_assert(__builtin_offsetof(rasm_particle_state, position_velocity) == 0U, "__builtin_offsetof(rasm_particle_state, position_velocity) == 0U");
static_assert(__builtin_offsetof(rasm_particle_state, color) == 16U, "__builtin_offsetof(rasm_particle_state, color) == 16U");
static_assert(__builtin_offsetof(rasm_particle_state, life) == 32U, "__builtin_offsetof(rasm_particle_state, life) == 32U");
static_assert(__builtin_offsetof(rasm_particle_state, size) == 36U, "__builtin_offsetof(rasm_particle_state, size) == 36U");
static_assert(__builtin_offsetof(rasm_particle_state, active) == 40U, "__builtin_offsetof(rasm_particle_state, active) == 40U");
static_assert(__builtin_offsetof(rasm_particle_state, seed) == 44U, "__builtin_offsetof(rasm_particle_state, seed) == 44U");

static_assert(sizeof(rasm_reaction_diffusion_uniforms) == 24U, "sizeof(rasm_reaction_diffusion_uniforms) == 24U");
static_assert(alignof(rasm_reaction_diffusion_uniforms) == 4U, "alignof(rasm_reaction_diffusion_uniforms) == 4U");
static_assert(__builtin_offsetof(rasm_reaction_diffusion_uniforms, feed_rate) == 0U, "__builtin_offsetof(rasm_reaction_diffusion_uniforms, feed_rate) == 0U");
static_assert(__builtin_offsetof(rasm_reaction_diffusion_uniforms, kill_rate) == 4U, "__builtin_offsetof(rasm_reaction_diffusion_uniforms, kill_rate) == 4U");
static_assert(__builtin_offsetof(rasm_reaction_diffusion_uniforms, diffusion_a) == 8U, "__builtin_offsetof(rasm_reaction_diffusion_uniforms, diffusion_a) == 8U");
static_assert(__builtin_offsetof(rasm_reaction_diffusion_uniforms, diffusion_b) == 12U, "__builtin_offsetof(rasm_reaction_diffusion_uniforms, diffusion_b) == 12U");
static_assert(__builtin_offsetof(rasm_reaction_diffusion_uniforms, delta_time) == 16U, "__builtin_offsetof(rasm_reaction_diffusion_uniforms, delta_time) == 16U");
static_assert(__builtin_offsetof(rasm_reaction_diffusion_uniforms, tint_shift) == 20U, "__builtin_offsetof(rasm_reaction_diffusion_uniforms, tint_shift) == 20U");

static_assert(sizeof(rasm_plasma_uniforms) == 32U, "sizeof(rasm_plasma_uniforms) == 32U");
static_assert(alignof(rasm_plasma_uniforms) == 16U, "alignof(rasm_plasma_uniforms) == 16U");
static_assert(__builtin_offsetof(rasm_plasma_uniforms, bounds) == 0U, "__builtin_offsetof(rasm_plasma_uniforms, bounds) == 0U");
static_assert(__builtin_offsetof(rasm_plasma_uniforms, time) == 16U, "__builtin_offsetof(rasm_plasma_uniforms, time) == 16U");
static_assert(__builtin_offsetof(rasm_plasma_uniforms, frequency) == 20U, "__builtin_offsetof(rasm_plasma_uniforms, frequency) == 20U");
static_assert(__builtin_offsetof(rasm_plasma_uniforms, speed) == 24U, "__builtin_offsetof(rasm_plasma_uniforms, speed) == 24U");
static_assert(__builtin_offsetof(rasm_plasma_uniforms, intensity) == 28U, "__builtin_offsetof(rasm_plasma_uniforms, intensity) == 28U");

static_assert(sizeof(rasm_layer_effect_uniforms) == 160U, "sizeof(rasm_layer_effect_uniforms) == 160U");
static_assert(alignof(rasm_layer_effect_uniforms) == 16U, "alignof(rasm_layer_effect_uniforms) == 16U");
static_assert(__builtin_offsetof(rasm_layer_effect_uniforms, drop_shadow_color) == 0U, "__builtin_offsetof(rasm_layer_effect_uniforms, drop_shadow_color) == 0U");
static_assert(__builtin_offsetof(rasm_layer_effect_uniforms, inner_shadow_color) == 16U, "__builtin_offsetof(rasm_layer_effect_uniforms, inner_shadow_color) == 16U");
static_assert(__builtin_offsetof(rasm_layer_effect_uniforms, outer_glow_color) == 32U, "__builtin_offsetof(rasm_layer_effect_uniforms, outer_glow_color) == 32U");
static_assert(__builtin_offsetof(rasm_layer_effect_uniforms, inner_glow_color) == 48U, "__builtin_offsetof(rasm_layer_effect_uniforms, inner_glow_color) == 48U");
static_assert(__builtin_offsetof(rasm_layer_effect_uniforms, stroke_color) == 64U, "__builtin_offsetof(rasm_layer_effect_uniforms, stroke_color) == 64U");
static_assert(__builtin_offsetof(rasm_layer_effect_uniforms, bevel_highlight_color) == 80U, "__builtin_offsetof(rasm_layer_effect_uniforms, bevel_highlight_color) == 80U");
static_assert(__builtin_offsetof(rasm_layer_effect_uniforms, bevel_shadow_color) == 96U, "__builtin_offsetof(rasm_layer_effect_uniforms, bevel_shadow_color) == 96U");
static_assert(__builtin_offsetof(rasm_layer_effect_uniforms, drop_shadow_offset) == 112U, "__builtin_offsetof(rasm_layer_effect_uniforms, drop_shadow_offset) == 112U");
static_assert(__builtin_offsetof(rasm_layer_effect_uniforms, inner_shadow_offset) == 120U, "__builtin_offsetof(rasm_layer_effect_uniforms, inner_shadow_offset) == 120U");
static_assert(__builtin_offsetof(rasm_layer_effect_uniforms, drop_shadow_radius) == 128U, "__builtin_offsetof(rasm_layer_effect_uniforms, drop_shadow_radius) == 128U");
static_assert(__builtin_offsetof(rasm_layer_effect_uniforms, inner_shadow_radius) == 132U, "__builtin_offsetof(rasm_layer_effect_uniforms, inner_shadow_radius) == 132U");
static_assert(__builtin_offsetof(rasm_layer_effect_uniforms, outer_glow_radius) == 136U, "__builtin_offsetof(rasm_layer_effect_uniforms, outer_glow_radius) == 136U");
static_assert(__builtin_offsetof(rasm_layer_effect_uniforms, inner_glow_radius) == 140U, "__builtin_offsetof(rasm_layer_effect_uniforms, inner_glow_radius) == 140U");
static_assert(__builtin_offsetof(rasm_layer_effect_uniforms, stroke_width) == 144U, "__builtin_offsetof(rasm_layer_effect_uniforms, stroke_width) == 144U");
static_assert(__builtin_offsetof(rasm_layer_effect_uniforms, bevel_depth) == 148U, "__builtin_offsetof(rasm_layer_effect_uniforms, bevel_depth) == 148U");
static_assert(__builtin_offsetof(rasm_layer_effect_uniforms, stroke_position) == 152U, "__builtin_offsetof(rasm_layer_effect_uniforms, stroke_position) == 152U");
static_assert(__builtin_offsetof(rasm_layer_effect_uniforms, flags) == 156U, "__builtin_offsetof(rasm_layer_effect_uniforms, flags) == 156U");

static_assert(sizeof(rasm_edt_uniforms) == 16U, "sizeof(rasm_edt_uniforms) == 16U");
static_assert(alignof(rasm_edt_uniforms) == 4U, "alignof(rasm_edt_uniforms) == 4U");
static_assert(__builtin_offsetof(rasm_edt_uniforms, width) == 0U, "__builtin_offsetof(rasm_edt_uniforms, width) == 0U");
static_assert(__builtin_offsetof(rasm_edt_uniforms, height) == 4U, "__builtin_offsetof(rasm_edt_uniforms, height) == 4U");
static_assert(__builtin_offsetof(rasm_edt_uniforms, alpha_threshold) == 8U, "__builtin_offsetof(rasm_edt_uniforms, alpha_threshold) == 8U");
static_assert(__builtin_offsetof(rasm_edt_uniforms, invert_mask) == 12U, "__builtin_offsetof(rasm_edt_uniforms, invert_mask) == 12U");
