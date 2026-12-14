#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <simd/vector_types.h>
#include <stdint.h>
#endif

#include "../shading/color.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum shader_texture_channel : uint32_t {
    shader_texture_channel_red = 0U,
    shader_texture_channel_green = 1U,
    shader_texture_channel_blue = 2U,
    shader_texture_channel_alpha = 3U,
} shader_texture_channel;

typedef enum shader_coverage_kind : uint32_t {
    shader_coverage_kind_constant = 0U,
    shader_coverage_kind_linear = 1U,
    shader_coverage_kind_rounded = 2U,
    shader_coverage_kind_stretched = 3U,
    shader_coverage_kind_contained = 4U,
    shader_coverage_kind_covering = 5U,
} shader_coverage_kind;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct shader_effect_frame {
    float pixel;
    rasm_metal_display_encoding encoding;
    int32_t size;
} shader_effect_frame;

typedef struct shader_coverage {
    simd_float4 shape;
    shader_coverage_kind kind;
    uint32_t inverted;
    float radius;
    float feather;
} shader_coverage;

static_assert(sizeof(shader_texture_channel) == 4U);
static_assert(sizeof(shader_coverage_kind) == 4U);
static_assert(sizeof(shader_effect_frame) == 12U && alignof(shader_effect_frame) == 4U);
static_assert(sizeof(shader_coverage) == 32U && alignof(shader_coverage) == 16U);
