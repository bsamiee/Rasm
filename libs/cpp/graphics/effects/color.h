#pragma once

#include <simd/vector_types.h>

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <stdint.h>
#endif

// --- [MODELS] --------------------------------------------------------------------------

typedef struct shader_gamut_grade {
    simd_float4 gain;
    float gamma;
    float compression;
} shader_gamut_grade;

typedef struct shader_primary_grade {
    simd_float4 slope;
    simd_float4 offset;
    simd_float4 power;
    float saturation;
} shader_primary_grade;

typedef struct shader_color_mixer {
    float hue;
    float saturation;
    float luminance;
    float tint;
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
} shader_tone_map;

typedef struct shader_clarity {
    float radius;
    float amount;
} shader_clarity;

typedef struct shader_color_blend {
    uint32_t seed;
} shader_color_blend;

typedef struct shader_thermal {
    float amount;
} shader_thermal;

typedef struct shader_chroma_key {
    float tolerance;
    float softness;
} shader_chroma_key;

typedef struct shader_vignette {
    float strength;
    float roundness;
} shader_vignette;

typedef struct shader_matte {
    float threshold;
    float softness;
} shader_matte;

static_assert(sizeof(shader_gamut_grade) == 32U && alignof(shader_gamut_grade) == 16U);
static_assert(sizeof(shader_primary_grade) == 64U && alignof(shader_primary_grade) == 16U);
static_assert(sizeof(shader_color_mixer) == 16U && alignof(shader_color_mixer) == 4U);
static_assert(sizeof(shader_tone_shape) == 16U && alignof(shader_tone_shape) == 4U);
static_assert(sizeof(shader_tone_map) == 8U && alignof(shader_tone_map) == 4U);
static_assert(sizeof(shader_clarity) == 8U && alignof(shader_clarity) == 4U);
static_assert(sizeof(shader_color_blend) == 4U && alignof(shader_color_blend) == 4U);
static_assert(sizeof(shader_thermal) == 4U && alignof(shader_thermal) == 4U);
static_assert(sizeof(shader_chroma_key) == 8U && alignof(shader_chroma_key) == 4U);
static_assert(sizeof(shader_vignette) == 8U && alignof(shader_vignette) == 4U);
static_assert(sizeof(shader_matte) == 8U && alignof(shader_matte) == 4U);
