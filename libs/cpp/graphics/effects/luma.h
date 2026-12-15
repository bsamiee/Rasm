#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <simd/vector_types.h>
#endif

#include "../shading/color.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct shader_luma_sampling {
    simd_uint2 grid;
    rasm_metal_pixel_encoding pixels;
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

static_assert(sizeof(shader_luma_sampling) == 16U && alignof(shader_luma_sampling) == 8U);
static_assert(sizeof(shader_luma_reduce_result) == 8U && alignof(shader_luma_reduce_result) == 4U);
