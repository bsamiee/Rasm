#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <simd/vector_types.h>
#include <stdint.h>
#endif

#include "coverage.h"

// --- [TYPES] ---------------------------------------------------------------------------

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

// --- [FINISHES]

typedef struct shader_foil {
    shader_coverage coverage;
    simd_float2 tilt;
    float scale;
    float intensity;
    float shift;
    float turn;
    float depth;
    uint32_t seed;
} shader_foil;

typedef struct shader_glitter {
    shader_coverage coverage;
    simd_float2 tilt;
    float density;
    float threshold;
    uint32_t seed;
} shader_glitter;

typedef struct shader_coat {
    shader_coverage coverage;
    simd_float2 highlight;
    float roughness;
    float metalness;
    float brush;
} shader_coat;

typedef struct shader_sweep {
    shader_coverage coverage;
    simd_float2 axis;
    float progress;
    float width;
    float intensity;
} shader_sweep;

typedef struct shader_glare {
    shader_coverage coverage;
    simd_float2 center;
    float radius;
    float intensity;
} shader_glare;

// --- [LIGHTING]

typedef struct shader_bloom {
    float threshold;
    float knee;
    float radius;
    float intensity;
    float taps;
} shader_bloom;

typedef struct shader_lens_flare {
    simd_float2 origin;
    float intensity;
    float streak;
} shader_lens_flare;

typedef struct shader_god_rays {
    simd_float2 origin;
    float density;
    float decay;
    float weight;
    uint32_t steps;
} shader_god_rays;

typedef struct shader_rim_light {
    simd_float2 facing;
    float width;
    float intensity;
} shader_rim_light;

typedef struct shader_layer_styles {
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
} shader_layer_styles;

typedef struct shader_edt {
    uint32_t width;
    uint32_t height;
    float alpha_threshold;
    uint32_t invert_mask;
} shader_edt;

typedef struct shader_backlit_tile {
    float radius;
    float falloff;
    float strength;
} shader_backlit_tile;

typedef struct shader_ambient_wash {
    float phase;
    float opacity;
} shader_ambient_wash;

typedef struct shader_radiance {
    float reach;
    float intensity;
    float threshold;
} shader_radiance;

typedef struct shader_indirect_light {
    float radius;
    float occlusion;
    float bounce;
} shader_indirect_light;

static_assert(sizeof(shader_layer_effect_flags) == 4U);
static_assert(sizeof(shader_stroke_position) == 4U);
static_assert(sizeof(shader_foil) == 64U && alignof(shader_foil) == 16U);
static_assert(sizeof(shader_glitter) == 64U && alignof(shader_glitter) == 16U);
static_assert(sizeof(shader_coat) == 64U && alignof(shader_coat) == 16U);
static_assert(sizeof(shader_sweep) == 64U && alignof(shader_sweep) == 16U);
static_assert(sizeof(shader_glare) == 48U && alignof(shader_glare) == 16U);
static_assert(sizeof(shader_bloom) == 20U && alignof(shader_bloom) == 4U);
static_assert(sizeof(shader_lens_flare) == 16U && alignof(shader_lens_flare) == 8U);
static_assert(sizeof(shader_god_rays) == 24U && alignof(shader_god_rays) == 8U);
static_assert(sizeof(shader_rim_light) == 16U && alignof(shader_rim_light) == 8U);
static_assert(sizeof(shader_layer_styles) == 48U && alignof(shader_layer_styles) == 8U);
static_assert(sizeof(shader_edt) == 16U && alignof(shader_edt) == 4U);
static_assert(sizeof(shader_backlit_tile) == 12U && alignof(shader_backlit_tile) == 4U);
static_assert(sizeof(shader_ambient_wash) == 8U && alignof(shader_ambient_wash) == 4U);
static_assert(sizeof(shader_radiance) == 12U && alignof(shader_radiance) == 4U);
static_assert(sizeof(shader_indirect_light) == 12U && alignof(shader_indirect_light) == 4U);
