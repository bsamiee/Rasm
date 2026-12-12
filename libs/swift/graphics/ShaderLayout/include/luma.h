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

typedef struct rasm_luma_reduce_result {
#ifdef __METAL_VERSION__
    metal::atomic_float sum_luma;
    metal::atomic_float sum_weight;
#else
    float sum_luma;
    float sum_weight;
#endif
} rasm_luma_reduce_result;

static_assert(sizeof(rasm_luma_reduce_result) == 8U, "sizeof(rasm_luma_reduce_result) == 8U");
static_assert(alignof(rasm_luma_reduce_result) == 4U, "alignof(rasm_luma_reduce_result) == 4U");
static_assert(__builtin_offsetof(rasm_luma_reduce_result, sum_luma) == 0U, "__builtin_offsetof(rasm_luma_reduce_result, sum_luma) == 0U");
static_assert(__builtin_offsetof(rasm_luma_reduce_result, sum_weight) == 4U, "__builtin_offsetof(rasm_luma_reduce_result, sum_weight) == 4U");
