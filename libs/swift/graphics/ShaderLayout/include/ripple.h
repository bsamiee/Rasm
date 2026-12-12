#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#if !defined(__cplusplus) && __STDC_VERSION__ < 202311L
#include <assert.h>
#include <stdalign.h>
#endif
#include <simd/vector_types.h>
#include <stdint.h>
#endif

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_ripple_wave {
    simd_float4 origin_time;
    simd_float4 amp_freq_speed_decay;
} rasm_ripple_wave;

typedef struct rasm_ripple_uniforms {
    rasm_ripple_wave waves[8];
    uint32_t count;
    float time;
    float peak_offset;
    float reserved;
} rasm_ripple_uniforms;

static_assert(sizeof(rasm_ripple_wave) == 32U, "sizeof(rasm_ripple_wave) == 32U");
static_assert(alignof(rasm_ripple_wave) == 16U, "alignof(rasm_ripple_wave) == 16U");
static_assert(__builtin_offsetof(rasm_ripple_wave, origin_time) == 0U, "__builtin_offsetof(rasm_ripple_wave, origin_time) == 0U");
static_assert(__builtin_offsetof(rasm_ripple_wave, amp_freq_speed_decay) == 16U, "__builtin_offsetof(rasm_ripple_wave, amp_freq_speed_decay) == 16U");

static_assert(sizeof(rasm_ripple_uniforms) == 272U, "sizeof(rasm_ripple_uniforms) == 272U");
static_assert(alignof(rasm_ripple_uniforms) == 16U, "alignof(rasm_ripple_uniforms) == 16U");
static_assert(__builtin_offsetof(rasm_ripple_uniforms, waves) == 0U, "__builtin_offsetof(rasm_ripple_uniforms, waves) == 0U");
static_assert(__builtin_offsetof(rasm_ripple_uniforms, count) == 256U, "__builtin_offsetof(rasm_ripple_uniforms, count) == 256U");
static_assert(__builtin_offsetof(rasm_ripple_uniforms, time) == 260U, "__builtin_offsetof(rasm_ripple_uniforms, time) == 260U");
static_assert(__builtin_offsetof(rasm_ripple_uniforms, peak_offset) == 264U, "__builtin_offsetof(rasm_ripple_uniforms, peak_offset) == 264U");
static_assert(__builtin_offsetof(rasm_ripple_uniforms, reserved) == 268U, "__builtin_offsetof(rasm_ripple_uniforms, reserved) == 268U");
