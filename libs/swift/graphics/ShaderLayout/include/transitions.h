#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <simd/vector_types.h>
#include <stdint.h>
#endif

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_transition_uniforms {
    simd_float4 color;
    simd_float4 params;
    float progress;
    uint32_t mode;
    uint32_t edge;
    uint32_t rtl;
} rasm_transition_uniforms;

static_assert(sizeof(rasm_transition_uniforms) == 48U);
static_assert(alignof(rasm_transition_uniforms) == 16U);
static_assert(__builtin_offsetof(rasm_transition_uniforms, color) == 0U);
static_assert(__builtin_offsetof(rasm_transition_uniforms, params) == 16U);
static_assert(__builtin_offsetof(rasm_transition_uniforms, progress) == 32U);
static_assert(__builtin_offsetof(rasm_transition_uniforms, mode) == 36U);
static_assert(__builtin_offsetof(rasm_transition_uniforms, edge) == 40U);
static_assert(__builtin_offsetof(rasm_transition_uniforms, rtl) == 44U);
