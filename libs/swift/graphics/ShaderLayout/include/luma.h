#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#if !defined(__cplusplus) && __STDC_VERSION__ < 202311L
#include <assert.h>
#include <stdalign.h>
#endif
#endif

// --- [MODELS] --------------------------------------------------------------------------

typedef struct shader_luma_reduce_result {
#ifdef __METAL_VERSION__
    metal::atomic_float sum_luma;
    metal::atomic_float sum_weight;
#else
    float sum_luma;
    float sum_weight;
#endif
} shader_luma_reduce_result;

static_assert(sizeof(shader_luma_reduce_result) == 8U, "shader_luma_reduce_result size");
static_assert(alignof(shader_luma_reduce_result) == 4U, "shader_luma_reduce_result alignment");
static_assert(__builtin_offsetof(shader_luma_reduce_result, sum_luma) == 0U, "shader_luma_reduce_result.sum_luma offset");
static_assert(__builtin_offsetof(shader_luma_reduce_result, sum_weight) == 4U, "shader_luma_reduce_result.sum_weight offset");
