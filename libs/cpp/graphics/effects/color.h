#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <simd/vector_types.h>
#include <stdint.h>
#endif

#include "../imaging/color/luts.h"
#include "../shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum shader_cdl_space : uint32_t { shader_cdl_space_agx_log, shader_cdl_space_linear, shader_cdl_space_signal } shader_cdl_space;

typedef enum shader_tone_curve : uint32_t { shader_tone_curve_aces, shader_tone_curve_pbr_neutral, shader_tone_curve_reinhard, shader_tone_curve_filmic, shader_tone_curve_bt2390 } shader_tone_curve;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct shader_gamut_grade {
    simd_float4 gain;
    float gamma;
    float compression;
    float onset;
} shader_gamut_grade;

typedef struct shader_primary_grade {
    simd_float4 slope;
    simd_float4 offset;
    simd_float4 power;
    float saturation;
    shader_cdl_space space;
} shader_primary_grade;

typedef struct shader_color_mixer {
    float hue;
    float saturation;
    float luminance;
    float tint;
    float width;
    float softness;
    simd_float2 chroma;
    uint32_t linear;
} shader_color_mixer;

typedef struct shader_tone_shape {
    float lift;
    float gamma;
    float gain;
    float hue_kept;
} shader_tone_shape;

typedef struct shader_tone_map {
    float exposure;
    float amount;
    float bias;
    shader_tone_curve curve;
    uint32_t linear;
} shader_tone_map;

typedef struct shader_clarity {
    simd_float4 tone;
    float radius;
    float amount;
    float spatial_sigma;
    float range_sigma;
} shader_clarity;

typedef struct shader_color_blend {
    uint32_t seed;
    Blending_mode_code mode;
} shader_color_blend;

typedef struct shader_gradient_grade {
    float amount;
    uint32_t stops;
    simd_float2 lightness;
} shader_gradient_grade;

typedef struct shader_rgb_curves {
    simd_uint4 rows;
    float preserve;
} shader_rgb_curves;

typedef struct shader_cube_grade {
    Lut_interpolation_code interpolation;
    uint32_t size;
    packed_float3 domain_minimum;
    packed_float3 domain_maximum;
    shader_cdl_space space;
} shader_cube_grade;

typedef struct shader_color_matrix {
    simd_float4 red;
    simd_float4 green;
    simd_float4 blue;
} shader_color_matrix;

typedef struct shader_chroma_key {
    float tolerance;
    float softness;
    simd_float2 chroma;
    float spill;
    float spill_width;
    float spill_softness;
} shader_chroma_key;

typedef struct shader_vignette {
    packed_float2 center;
    float strength;
    float roundness;
    float reach;
    float highlights;
} shader_vignette;

typedef struct shader_matte {
    float threshold;
    float softness;
    uint32_t has_background;
    float contour_radius;
} shader_matte;

typedef struct shader_tone_hidden_row {
    packed_float3 color;
    packed_float3 position;
    float bias;
} shader_tone_hidden_row;

typedef struct shader_tone_output_row {
    packed_float4 first;
    packed_float4 second;
    float bias;
} shader_tone_output_row;

typedef struct shader_learned_tone_model {
    shader_tone_hidden_row hidden[8];
    shader_tone_output_row gain[3];
    shader_tone_output_row offset[3];
} shader_learned_tone_model;

typedef struct shader_learned_tone_grade {
    float strength;
    packed_float2 gain_stops;
    packed_float2 luminance;
} shader_learned_tone_grade;

static_assert(sizeof(shader_gamut_grade) == 32U && alignof(shader_gamut_grade) == 16U);
static_assert(sizeof(shader_primary_grade) == 64U && alignof(shader_primary_grade) == 16U);
static_assert(sizeof(shader_color_mixer) == 40U && alignof(shader_color_mixer) == 8U);
static_assert(sizeof(shader_tone_shape) == 16U && alignof(shader_tone_shape) == 4U);
static_assert(sizeof(shader_tone_map) == 20U && alignof(shader_tone_map) == 4U);
static_assert(sizeof(shader_clarity) == 32U && alignof(shader_clarity) == 16U);
static_assert(sizeof(shader_color_blend) == 8U && alignof(shader_color_blend) == 4U);
static_assert(sizeof(shader_gradient_grade) == 16U && alignof(shader_gradient_grade) == 8U);
static_assert(sizeof(shader_rgb_curves) == 32U && alignof(shader_rgb_curves) == 16U);
static_assert(sizeof(shader_cube_grade) == 36U && alignof(shader_cube_grade) == 4U);
static_assert(sizeof(shader_color_matrix) == 48U && alignof(shader_color_matrix) == 16U);
static_assert(sizeof(shader_chroma_key) == 32U && alignof(shader_chroma_key) == 8U);
static_assert(sizeof(shader_vignette) == 24U && alignof(shader_vignette) == 4U);
static_assert(sizeof(shader_matte) == 16U && alignof(shader_matte) == 4U);
static_assert(sizeof(shader_tone_hidden_row) == 7U * sizeof(float) && alignof(shader_tone_hidden_row) == alignof(float));
static_assert(sizeof(shader_tone_output_row) == 9U * sizeof(float) && alignof(shader_tone_output_row) == alignof(float));
static_assert(sizeof(shader_learned_tone_model) == 110U * sizeof(float) && alignof(shader_learned_tone_model) == alignof(float));
static_assert(sizeof(shader_learned_tone_grade) == 20U && alignof(shader_learned_tone_grade) == alignof(float));
