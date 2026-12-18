#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <simd/vector_types.h>
#include <stdint.h>
#endif

#include "../shading/color.h"
#include "../shading/primitives.h"
#include "../shading/scatter.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum shader_texture_channel : uint32_t {
    shader_texture_channel_red = 0U,
    shader_texture_channel_green = 1U,
    shader_texture_channel_blue = 2U,
    shader_texture_channel_alpha = 3U
} shader_texture_channel;

typedef enum shader_coverage_kind : uint32_t {
    shader_coverage_kind_constant = 0U,
    shader_coverage_kind_linear = 1U,
    shader_coverage_kind_rounded = 2U,
    shader_coverage_kind_clouds = 3U,
    shader_coverage_kind_clusters = 4U,
    shader_coverage_kind_light = 5U,
    shader_coverage_kind_stretched = 6U,
    shader_coverage_kind_contained = 7U,
    shader_coverage_kind_covering = 8U,
    shader_coverage_kind_focal = 9U
} shader_coverage_kind;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct shader_effect_frame {
    float pixel;
    metal_display_encoding encoding;
    int32_t size;
} shader_effect_frame;

typedef struct shader_coverage {
    simd_float4 shape;
    shader_coverage_kind kind;
    uint32_t inverted;
    float radius;
    float feather;
    uint32_t seed;
} shader_coverage;

typedef struct shader_varying {
    shader_coverage coverage;
    float value;
    float least;
} shader_varying;

typedef struct shader_scatter {
    shader_coverage density;
    shader_coverage size;
    shader_coverage gain;
    metal_scatter_parameters elements;
} shader_scatter;

typedef struct shader_limit {
    shader_coverage coverage;
    float mix;
    Blending_mode_code mode;
} shader_limit;

typedef struct shader_luma_sampling {
    simd_uint2 grid;
    metal_pixel_encoding pixels;
} shader_luma_sampling;

typedef struct shader_luma_reduce_result {
#ifdef __METAL_VERSION__
    metal::atomic_float sum_luma;
    metal::atomic_float sum_weight;
#else
    float sum_luma;
    float sum_weight;
#endif
} shader_luma_reduce_result;

static_assert(sizeof(shader_texture_channel) == 4U && alignof(shader_texture_channel) == 4U);
static_assert(sizeof(shader_coverage_kind) == 4U && alignof(shader_coverage_kind) == 4U);
static_assert(sizeof(shader_effect_frame) == 12U && alignof(shader_effect_frame) == 4U);
static_assert(sizeof(shader_coverage) == 48U && alignof(shader_coverage) == 16U);
static_assert(sizeof(shader_varying) == 64U && alignof(shader_varying) == 16U);
static_assert(sizeof(shader_scatter) == 272U && alignof(shader_scatter) == 16U);
static_assert(sizeof(shader_limit) == 64U && alignof(shader_limit) == 16U);
static_assert(sizeof(shader_luma_sampling) == 16U && alignof(shader_luma_sampling) == 8U);
static_assert(sizeof(shader_luma_reduce_result) == 8U && alignof(shader_luma_reduce_result) == 4U);
