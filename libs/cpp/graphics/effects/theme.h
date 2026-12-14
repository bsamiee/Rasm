#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <simd/vector_types.h>
#endif

// --- [MODELS] --------------------------------------------------------------------------

typedef struct shader_theme_uniforms {
    simd_float4 canvas;
    simd_float4 surface;
    simd_float4 panel;
    simd_float4 overlay;
    simd_float4 primary_ink;
    simd_float4 secondary_ink;
    simd_float4 muted_ink;
    simd_float4 border;
    simd_float4 border_subtle;
    simd_float4 accent;
    simd_float4 selection;
    simd_float4 scrim;
    simd_float4 shadow;
    float corner_radius;
    float hairline_width;
    float contrast_scale;
    float pixel_scale;
} shader_theme_uniforms;

static_assert(sizeof(shader_theme_uniforms) == 224U && alignof(shader_theme_uniforms) == 16U);
