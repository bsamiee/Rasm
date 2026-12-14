#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <simd/vector_types.h>
#include <stdint.h>
#endif

// --- [MODELS] --------------------------------------------------------------------------

typedef struct shader_ripple_wave {
    simd_float4 origin_time_crest;
    simd_float4 amp_freq_speed_decay;
} shader_ripple_wave;

typedef struct shader_ripple_uniforms {
    shader_ripple_wave waves[8];
    uint32_t count;
    float peak_offset;
    float reserved[2];
} shader_ripple_uniforms;

static_assert(sizeof(shader_ripple_wave) == 32U && alignof(shader_ripple_wave) == 16U);
static_assert(sizeof(shader_ripple_uniforms) == 272U && alignof(shader_ripple_uniforms) == 16U);
