#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <simd/vector_types.h>
#include <stdint.h>
#endif

// --- [MODELS] --------------------------------------------------------------------------

typedef struct shader_blur_image_field {
    simd_float4 extent;
    uint32_t fit;
    uint32_t channel;
    float feather;
    uint32_t reserved;
} shader_blur_image_field;

typedef struct shader_surface_blur_uniforms {
    simd_float4 parameters;
    simd_float4 geometry;
    simd_float4 coverage;
    simd_float4 tint;
    shader_blur_image_field radius_field;
    shader_blur_image_field application_mask;
    float pixel_length;
    float taps;
    uint32_t edge;
    uint32_t mode;
    uint32_t source_encoding;
    uint32_t destination_encoding;
    float max_lod;
    uint32_t reserved;
    simd_float2 extent;
} shader_surface_blur_uniforms;

static_assert(sizeof(shader_blur_image_field) == 32U && alignof(shader_blur_image_field) == 16U);
static_assert(sizeof(shader_surface_blur_uniforms) == 176U && alignof(shader_surface_blur_uniforms) == 16U);
