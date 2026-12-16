#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <simd/vector_types.h>
#include <stdint.h>
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum shader_field_basis : uint32_t { shader_field_basis_gradient, shader_field_basis_voronoi, shader_field_basis_wave } shader_field_basis;

typedef enum shader_grid_pattern : uint32_t { shader_grid_pattern_grid, shader_grid_pattern_dots, shader_grid_pattern_checker } shader_grid_pattern;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct shader_reaction_diffusion_uniforms {
    float feed_rate;
    float kill_rate;
    float diffusion_a;
    float diffusion_b;
    float delta_time;
} shader_reaction_diffusion_uniforms;

typedef struct shader_plasma_uniforms {
    float time;
    float frequency;
    float speed;
    float intensity;
} shader_plasma_uniforms;

typedef struct shader_theme_backdrop {
    float travel;
    float accent;
    uint32_t seed;
} shader_theme_backdrop;

typedef struct shader_starfield {
    float travel;
    float density;
    float nebula;
    uint32_t seed;
} shader_starfield;

typedef struct shader_depth_fog {
    float density;
    float scale;
    float travel;
    uint32_t seed;
} shader_depth_fog;

typedef struct shader_noise_field {
    float scale;
    float phase;
    float opacity;
    shader_field_basis basis;
    uint32_t seed;
} shader_noise_field;

typedef struct shader_reaction_pattern {
    float scale;
    float feed;
    float kill;
    float diffusion_a;
    float diffusion_b;
    float drift;
    float opacity;
    uint32_t seed;
} shader_reaction_pattern;

typedef struct shader_plasma_field {
    float frequency;
    float phase;
    float intensity;
} shader_plasma_field;

typedef struct shader_lightning {
    simd_float2 start;
    simd_float2 end;
    float jitter;
    float thickness;
    float phase;
    uint32_t seed;
} shader_lightning;

typedef struct shader_dust_veil {
    float scale;
    float drift;
    float intensity;
    uint32_t seed;
} shader_dust_veil;

typedef struct shader_bokeh_field {
    float density;
    float radius;
    float travel;
    uint32_t seed;
} shader_bokeh_field;

typedef struct shader_pattern_grid {
    float spacing;
    float stroke;
    float radius;
    shader_grid_pattern pattern;
} shader_pattern_grid;

typedef struct shader_shape_composer {
    simd_float2 center;
    float corner;
    float smoothing;
    float rim;
    float radius;
} shader_shape_composer;

typedef struct shader_alpha_outline {
    float reach;
} shader_alpha_outline;

static_assert(sizeof(shader_reaction_diffusion_uniforms) == 20U && alignof(shader_reaction_diffusion_uniforms) == 4U);
static_assert(sizeof(shader_plasma_uniforms) == 16U && alignof(shader_plasma_uniforms) == 4U);
static_assert(sizeof(shader_theme_backdrop) == 12U && alignof(shader_theme_backdrop) == 4U);
static_assert(sizeof(shader_starfield) == 16U && alignof(shader_starfield) == 4U);
static_assert(sizeof(shader_depth_fog) == 16U && alignof(shader_depth_fog) == 4U);
static_assert(sizeof(shader_noise_field) == 20U && alignof(shader_noise_field) == 4U);
static_assert(sizeof(shader_reaction_pattern) == 32U && alignof(shader_reaction_pattern) == 4U);
static_assert(sizeof(shader_plasma_field) == 12U && alignof(shader_plasma_field) == 4U);
static_assert(sizeof(shader_lightning) == 32U && alignof(shader_lightning) == 8U);
static_assert(sizeof(shader_dust_veil) == 16U && alignof(shader_dust_veil) == 4U);
static_assert(sizeof(shader_bokeh_field) == 16U && alignof(shader_bokeh_field) == 4U);
static_assert(sizeof(shader_pattern_grid) == 16U && alignof(shader_pattern_grid) == 4U);
static_assert(sizeof(shader_shape_composer) == 24U && alignof(shader_shape_composer) == 8U);
static_assert(sizeof(shader_alpha_outline) == 4U && alignof(shader_alpha_outline) == 4U);
static_assert(sizeof(shader_field_basis) == 4U && alignof(shader_field_basis) == 4U);
static_assert(sizeof(shader_grid_pattern) == 4U && alignof(shader_grid_pattern) == 4U);
