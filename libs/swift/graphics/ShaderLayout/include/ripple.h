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

typedef struct shader_ripple_wave {
    simd_float4 origin_time;
    simd_float4 amp_freq_speed_decay;
} shader_ripple_wave;

typedef struct shader_ripple_uniforms {
    shader_ripple_wave waves[8];
    uint32_t count;
    float time;
    float peak_offset;
    float reserved;
} shader_ripple_uniforms;

static_assert(sizeof(shader_ripple_wave) == 32U, "shader_ripple_wave size");
static_assert(alignof(shader_ripple_wave) == 16U, "shader_ripple_wave alignment");
static_assert(__builtin_offsetof(shader_ripple_wave, origin_time) == 0U, "shader_ripple_wave.origin_time offset");
static_assert(__builtin_offsetof(shader_ripple_wave, amp_freq_speed_decay) == 16U, "shader_ripple_wave.amp_freq_speed_decay offset");

static_assert(sizeof(shader_ripple_uniforms) == 272U, "shader_ripple_uniforms size");
static_assert(alignof(shader_ripple_uniforms) == 16U, "shader_ripple_uniforms alignment");
static_assert(__builtin_offsetof(shader_ripple_uniforms, waves) == 0U, "shader_ripple_uniforms.waves offset");
static_assert(__builtin_offsetof(shader_ripple_uniforms, count) == 256U, "shader_ripple_uniforms.count offset");
static_assert(__builtin_offsetof(shader_ripple_uniforms, time) == 260U, "shader_ripple_uniforms.time offset");
static_assert(__builtin_offsetof(shader_ripple_uniforms, peak_offset) == 264U, "shader_ripple_uniforms.peak_offset offset");
static_assert(__builtin_offsetof(shader_ripple_uniforms, reserved) == 268U, "shader_ripple_uniforms.reserved offset");
