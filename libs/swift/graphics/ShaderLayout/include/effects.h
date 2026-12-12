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

static_assert(sizeof(shader_clear_glass_flags) == 4U, "shader_clear_glass_flags size");

static_assert(sizeof(shader_blur_flags) == 4U, "shader_blur_flags size");

static_assert(sizeof(shader_layer_effect_flags) == 4U, "shader_layer_effect_flags size");

static_assert(sizeof(shader_stroke_position) == 4U, "shader_stroke_position size");

static_assert(sizeof(shader_effect_uniforms) == 96U, "shader_effect_uniforms size");
static_assert(alignof(shader_effect_uniforms) == 16U, "shader_effect_uniforms alignment");
static_assert(__builtin_offsetof(shader_effect_uniforms, primary) == 0U, "shader_effect_uniforms.primary offset");
static_assert(__builtin_offsetof(shader_effect_uniforms, secondary) == 16U, "shader_effect_uniforms.secondary offset");
static_assert(__builtin_offsetof(shader_effect_uniforms, params0) == 32U, "shader_effect_uniforms.params0 offset");
static_assert(__builtin_offsetof(shader_effect_uniforms, params1) == 48U, "shader_effect_uniforms.params1 offset");
static_assert(__builtin_offsetof(shader_effect_uniforms, params2) == 64U, "shader_effect_uniforms.params2 offset");
static_assert(__builtin_offsetof(shader_effect_uniforms, flags) == 80U, "shader_effect_uniforms.flags offset");
static_assert(__builtin_offsetof(shader_effect_uniforms, mode) == 84U, "shader_effect_uniforms.mode offset");
static_assert(__builtin_offsetof(shader_effect_uniforms, seed) == 88U, "shader_effect_uniforms.seed offset");
static_assert(__builtin_offsetof(shader_effect_uniforms, time) == 92U, "shader_effect_uniforms.time offset");

static_assert(sizeof(shader_clear_glass_uniforms) == 96U, "shader_clear_glass_uniforms size");
static_assert(alignof(shader_clear_glass_uniforms) == 16U, "shader_clear_glass_uniforms alignment");
static_assert(__builtin_offsetof(shader_clear_glass_uniforms, bounds) == 0U, "shader_clear_glass_uniforms.bounds offset");
static_assert(__builtin_offsetof(shader_clear_glass_uniforms, corner_radii) == 16U, "shader_clear_glass_uniforms.corner_radii offset");
static_assert(__builtin_offsetof(shader_clear_glass_uniforms, tint_color) == 32U, "shader_clear_glass_uniforms.tint_color offset");
static_assert(__builtin_offsetof(shader_clear_glass_uniforms, rim_color) == 48U, "shader_clear_glass_uniforms.rim_color offset");
static_assert(__builtin_offsetof(shader_clear_glass_uniforms, feather) == 64U, "shader_clear_glass_uniforms.feather offset");
static_assert(__builtin_offsetof(shader_clear_glass_uniforms, bend) == 68U, "shader_clear_glass_uniforms.bend offset");
static_assert(__builtin_offsetof(shader_clear_glass_uniforms, dispersion) == 72U, "shader_clear_glass_uniforms.dispersion offset");
static_assert(__builtin_offsetof(shader_clear_glass_uniforms, frost) == 76U, "shader_clear_glass_uniforms.frost offset");
static_assert(__builtin_offsetof(shader_clear_glass_uniforms, rim_width) == 80U, "shader_clear_glass_uniforms.rim_width offset");
static_assert(__builtin_offsetof(shader_clear_glass_uniforms, refractive_index) == 84U, "shader_clear_glass_uniforms.refractive_index offset");
static_assert(__builtin_offsetof(shader_clear_glass_uniforms, flags) == 88U, "shader_clear_glass_uniforms.flags offset");
static_assert(__builtin_offsetof(shader_clear_glass_uniforms, specular_strength) == 92U, "shader_clear_glass_uniforms.specular_strength offset");

static_assert(sizeof(shader_liquid_lens_uniforms) == 96U, "shader_liquid_lens_uniforms size");
static_assert(alignof(shader_liquid_lens_uniforms) == 16U, "shader_liquid_lens_uniforms alignment");
static_assert(__builtin_offsetof(shader_liquid_lens_uniforms, bounds) == 0U, "shader_liquid_lens_uniforms.bounds offset");
static_assert(__builtin_offsetof(shader_liquid_lens_uniforms, tint_color) == 16U, "shader_liquid_lens_uniforms.tint_color offset");
static_assert(__builtin_offsetof(shader_liquid_lens_uniforms, rim_color) == 32U, "shader_liquid_lens_uniforms.rim_color offset");
static_assert(__builtin_offsetof(shader_liquid_lens_uniforms, center) == 48U, "shader_liquid_lens_uniforms.center offset");
static_assert(__builtin_offsetof(shader_liquid_lens_uniforms, extent) == 56U, "shader_liquid_lens_uniforms.extent offset");
static_assert(__builtin_offsetof(shader_liquid_lens_uniforms, corner_radius) == 64U, "shader_liquid_lens_uniforms.corner_radius offset");
static_assert(__builtin_offsetof(shader_liquid_lens_uniforms, thickness) == 68U, "shader_liquid_lens_uniforms.thickness offset");
static_assert(__builtin_offsetof(shader_liquid_lens_uniforms, refractive_index) == 72U, "shader_liquid_lens_uniforms.refractive_index offset");
static_assert(__builtin_offsetof(shader_liquid_lens_uniforms, dispersion) == 76U, "shader_liquid_lens_uniforms.dispersion offset");
static_assert(__builtin_offsetof(shader_liquid_lens_uniforms, fresnel_strength) == 80U, "shader_liquid_lens_uniforms.fresnel_strength offset");
static_assert(__builtin_offsetof(shader_liquid_lens_uniforms, band_angle) == 84U, "shader_liquid_lens_uniforms.band_angle offset");
static_assert(__builtin_offsetof(shader_liquid_lens_uniforms, band_width) == 88U, "shader_liquid_lens_uniforms.band_width offset");
static_assert(__builtin_offsetof(shader_liquid_lens_uniforms, flags) == 92U, "shader_liquid_lens_uniforms.flags offset");

static_assert(sizeof(shader_blur_uniforms) == 24U, "shader_blur_uniforms size");
static_assert(alignof(shader_blur_uniforms) == 8U, "shader_blur_uniforms alignment");
static_assert(__builtin_offsetof(shader_blur_uniforms, direction) == 0U, "shader_blur_uniforms.direction offset");
static_assert(__builtin_offsetof(shader_blur_uniforms, radius) == 8U, "shader_blur_uniforms.radius offset");
static_assert(__builtin_offsetof(shader_blur_uniforms, sigma) == 12U, "shader_blur_uniforms.sigma offset");
static_assert(__builtin_offsetof(shader_blur_uniforms, tap_count) == 16U, "shader_blur_uniforms.tap_count offset");
static_assert(__builtin_offsetof(shader_blur_uniforms, flags) == 20U, "shader_blur_uniforms.flags offset");

static_assert(sizeof(shader_particle_uniforms) == 48U, "shader_particle_uniforms size");
static_assert(alignof(shader_particle_uniforms) == 16U, "shader_particle_uniforms alignment");
static_assert(__builtin_offsetof(shader_particle_uniforms, bounds) == 0U, "shader_particle_uniforms.bounds offset");
static_assert(__builtin_offsetof(shader_particle_uniforms, gravity) == 16U, "shader_particle_uniforms.gravity offset");
static_assert(__builtin_offsetof(shader_particle_uniforms, delta_time) == 32U, "shader_particle_uniforms.delta_time offset");
static_assert(__builtin_offsetof(shader_particle_uniforms, damping) == 36U, "shader_particle_uniforms.damping offset");
static_assert(__builtin_offsetof(shader_particle_uniforms, particle_count) == 40U, "shader_particle_uniforms.particle_count offset");
static_assert(__builtin_offsetof(shader_particle_uniforms, seed) == 44U, "shader_particle_uniforms.seed offset");

static_assert(sizeof(shader_particle_state) == 48U, "shader_particle_state size");
static_assert(alignof(shader_particle_state) == 16U, "shader_particle_state alignment");
static_assert(__builtin_offsetof(shader_particle_state, position_velocity) == 0U, "shader_particle_state.position_velocity offset");
static_assert(__builtin_offsetof(shader_particle_state, color) == 16U, "shader_particle_state.color offset");
static_assert(__builtin_offsetof(shader_particle_state, life) == 32U, "shader_particle_state.life offset");
static_assert(__builtin_offsetof(shader_particle_state, size) == 36U, "shader_particle_state.size offset");
static_assert(__builtin_offsetof(shader_particle_state, active) == 40U, "shader_particle_state.active offset");
static_assert(__builtin_offsetof(shader_particle_state, seed) == 44U, "shader_particle_state.seed offset");

static_assert(sizeof(shader_reaction_diffusion_uniforms) == 24U, "shader_reaction_diffusion_uniforms size");
static_assert(alignof(shader_reaction_diffusion_uniforms) == 4U, "shader_reaction_diffusion_uniforms alignment");
static_assert(__builtin_offsetof(shader_reaction_diffusion_uniforms, feed_rate) == 0U, "shader_reaction_diffusion_uniforms.feed_rate offset");
static_assert(__builtin_offsetof(shader_reaction_diffusion_uniforms, kill_rate) == 4U, "shader_reaction_diffusion_uniforms.kill_rate offset");
static_assert(__builtin_offsetof(shader_reaction_diffusion_uniforms, diffusion_a) == 8U, "shader_reaction_diffusion_uniforms.diffusion_a offset");
static_assert(__builtin_offsetof(shader_reaction_diffusion_uniforms, diffusion_b) == 12U, "shader_reaction_diffusion_uniforms.diffusion_b offset");
static_assert(__builtin_offsetof(shader_reaction_diffusion_uniforms, delta_time) == 16U, "shader_reaction_diffusion_uniforms.delta_time offset");
static_assert(__builtin_offsetof(shader_reaction_diffusion_uniforms, tint_shift) == 20U, "shader_reaction_diffusion_uniforms.tint_shift offset");

static_assert(sizeof(shader_plasma_uniforms) == 32U, "shader_plasma_uniforms size");
static_assert(alignof(shader_plasma_uniforms) == 16U, "shader_plasma_uniforms alignment");
static_assert(__builtin_offsetof(shader_plasma_uniforms, bounds) == 0U, "shader_plasma_uniforms.bounds offset");
static_assert(__builtin_offsetof(shader_plasma_uniforms, time) == 16U, "shader_plasma_uniforms.time offset");
static_assert(__builtin_offsetof(shader_plasma_uniforms, frequency) == 20U, "shader_plasma_uniforms.frequency offset");
static_assert(__builtin_offsetof(shader_plasma_uniforms, speed) == 24U, "shader_plasma_uniforms.speed offset");
static_assert(__builtin_offsetof(shader_plasma_uniforms, intensity) == 28U, "shader_plasma_uniforms.intensity offset");

static_assert(sizeof(shader_layer_effect_uniforms) == 160U, "shader_layer_effect_uniforms size");
static_assert(alignof(shader_layer_effect_uniforms) == 16U, "shader_layer_effect_uniforms alignment");
static_assert(__builtin_offsetof(shader_layer_effect_uniforms, drop_shadow_color) == 0U, "shader_layer_effect_uniforms.drop_shadow_color offset");
static_assert(__builtin_offsetof(shader_layer_effect_uniforms, inner_shadow_color) == 16U, "shader_layer_effect_uniforms.inner_shadow_color offset");
static_assert(__builtin_offsetof(shader_layer_effect_uniforms, outer_glow_color) == 32U, "shader_layer_effect_uniforms.outer_glow_color offset");
static_assert(__builtin_offsetof(shader_layer_effect_uniforms, inner_glow_color) == 48U, "shader_layer_effect_uniforms.inner_glow_color offset");
static_assert(__builtin_offsetof(shader_layer_effect_uniforms, stroke_color) == 64U, "shader_layer_effect_uniforms.stroke_color offset");
static_assert(__builtin_offsetof(shader_layer_effect_uniforms, bevel_highlight_color) == 80U, "shader_layer_effect_uniforms.bevel_highlight_color offset");
static_assert(__builtin_offsetof(shader_layer_effect_uniforms, bevel_shadow_color) == 96U, "shader_layer_effect_uniforms.bevel_shadow_color offset");
static_assert(__builtin_offsetof(shader_layer_effect_uniforms, drop_shadow_offset) == 112U, "shader_layer_effect_uniforms.drop_shadow_offset offset");
static_assert(__builtin_offsetof(shader_layer_effect_uniforms, inner_shadow_offset) == 120U, "shader_layer_effect_uniforms.inner_shadow_offset offset");
static_assert(__builtin_offsetof(shader_layer_effect_uniforms, drop_shadow_radius) == 128U, "shader_layer_effect_uniforms.drop_shadow_radius offset");
static_assert(__builtin_offsetof(shader_layer_effect_uniforms, inner_shadow_radius) == 132U, "shader_layer_effect_uniforms.inner_shadow_radius offset");
static_assert(__builtin_offsetof(shader_layer_effect_uniforms, outer_glow_radius) == 136U, "shader_layer_effect_uniforms.outer_glow_radius offset");
static_assert(__builtin_offsetof(shader_layer_effect_uniforms, inner_glow_radius) == 140U, "shader_layer_effect_uniforms.inner_glow_radius offset");
static_assert(__builtin_offsetof(shader_layer_effect_uniforms, stroke_width) == 144U, "shader_layer_effect_uniforms.stroke_width offset");
static_assert(__builtin_offsetof(shader_layer_effect_uniforms, bevel_depth) == 148U, "shader_layer_effect_uniforms.bevel_depth offset");
static_assert(__builtin_offsetof(shader_layer_effect_uniforms, stroke_position) == 152U, "shader_layer_effect_uniforms.stroke_position offset");
static_assert(__builtin_offsetof(shader_layer_effect_uniforms, flags) == 156U, "shader_layer_effect_uniforms.flags offset");

static_assert(sizeof(shader_edt_uniforms) == 16U, "shader_edt_uniforms size");
static_assert(alignof(shader_edt_uniforms) == 4U, "shader_edt_uniforms alignment");
static_assert(__builtin_offsetof(shader_edt_uniforms, width) == 0U, "shader_edt_uniforms.width offset");
static_assert(__builtin_offsetof(shader_edt_uniforms, height) == 4U, "shader_edt_uniforms.height offset");
static_assert(__builtin_offsetof(shader_edt_uniforms, alpha_threshold) == 8U, "shader_edt_uniforms.alpha_threshold offset");
static_assert(__builtin_offsetof(shader_edt_uniforms, invert_mask) == 12U, "shader_edt_uniforms.invert_mask offset");
