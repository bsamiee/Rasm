#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <simd/vector_types.h>
#include <stdint.h>
#endif

#include "../imaging/procedural/patterns.h"
#include "../imaging/procedural/shapes.h"
#include "../shading/aperture.h"
#include "../shading/hash.h"
#include "../shading/noise.h"
#include "../shading/primitives.h"
#include "coverage.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct shader_reaction_diffusion_uniforms {
    shader_varying feed_rate;
    shader_varying kill_rate;
    float diffusion_a;
    float diffusion_b;
    float delta_time;
} shader_reaction_diffusion_uniforms;

typedef struct shader_starfield {
    shader_scatter stars;
    metal_noise_source_parameters clouds;
    simd_float2 streak;
    float flight;
    float halo;
    float spikes;
    float points;
    float twinkle;
    float rate;
    float nebula;
    float density;
    float dust;
    float warm;
    simd_float2 variation;
    float jitter;
    float rotation;
    float ray_width;
    float margin;
    simd_float3 extinction;
    simd_float2 dust_range;
    uint32_t palette_count;
} shader_starfield;

typedef struct shader_noise_field {
    shader_coverage coverage;
    metal_noise_source_parameters source;
    metal_seed_parameters seed;
    simd_float2 axis;
    simd_float2 center;
    float contrast;
    float opacity;
    float depth;
    float falloff;
    uint32_t colors;
} shader_noise_field;

typedef struct shader_plasma_bands {
    float scale;
    float frequency;
    float warp;
    simd_float2 phase;
    float drift;
    float threshold;
    float opacity;
    uint32_t seed;
} shader_plasma_bands;

typedef struct shader_plasma_field {
    simd_float4 phase;
    float frequency;
    float intensity;
    float interference;
} shader_plasma_field;

typedef struct shader_lightning {
    Bolt_path path;
    metal_packed_float3x2 frame;
    float glow_reach;
    float glow_gain;
    float falloff;
    float support;
    float radiance;
    float flash;
    float units_per_point;
    uint32_t branches;
} shader_lightning;

typedef struct shader_bokeh_field {
    shader_scatter lights;
    metal_iris_parameters iris;
    float rim;
    float softness;
    float clipping;
    float eddy;
    float turbulence;
    float evolution;
    float depth;
    float variation;
    float focus;
    float defocus;
    float fringe;
    uint32_t strata;
} shader_bokeh_field;

typedef struct shader_pattern_grid {
    float spacing;
    float stroke;
    float radius;
    float aspect;
    float offset;
    float squash;
    int32_t offset_frequency;
    int32_t squash_frequency;
    float color_spread;
    metal_seed_parameters seed;
    Grid_pattern_code pattern;
} shader_pattern_grid;

typedef struct shader_shape_composer {
    shader_scatter copies;
    metal_noise_source_parameters grain;
    simd_float2 center;
    simd_float2 panel;
    float corner;
    float smoothing;
    float rim;
    float radius;
    float fill;
    float roughness;
    float frequency;
    float turn;
    float spread;
    uint32_t edge_seed;
} shader_shape_composer;

typedef struct shader_alpha_outline {
    shader_varying width;
    float reach;
    float alignment;
    float range;
} shader_alpha_outline;

static_assert(sizeof(shader_reaction_diffusion_uniforms) == 144U && alignof(shader_reaction_diffusion_uniforms) == 16U);
static_assert(sizeof(shader_starfield) == 480U && alignof(shader_starfield) == 16U);
static_assert(sizeof(shader_noise_field) == 208U && alignof(shader_noise_field) == 16U);
static_assert(sizeof(shader_plasma_bands) == 40U && alignof(shader_plasma_bands) == 8U);
static_assert(sizeof(shader_plasma_field) == 32U && alignof(shader_plasma_field) == 16U);
static_assert(sizeof(shader_lightning) == 108U && alignof(shader_lightning) == 4U);
static_assert(sizeof(shader_bokeh_field) == 352U && alignof(shader_bokeh_field) == 16U);
static_assert(sizeof(shader_pattern_grid) == 52U && alignof(shader_pattern_grid) == 4U);
static_assert(sizeof(shader_shape_composer) == 432U && alignof(shader_shape_composer) == 16U);
static_assert(sizeof(shader_alpha_outline) == 80U && alignof(shader_alpha_outline) == 16U);
