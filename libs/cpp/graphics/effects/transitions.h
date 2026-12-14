#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <simd/vector_types.h>
#include <stdint.h>
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum shader_paired_transition_field : uint32_t {
    shader_paired_transition_field_direction,
    shader_paired_transition_field_radial,
    shader_paired_transition_field_clock,
    shader_paired_transition_field_blinds,
    shader_paired_transition_field_grid,
    shader_paired_transition_field_noise,
    shader_paired_transition_field_samples,
    shader_paired_transition_field_texture,
    shader_paired_transition_field_luminance,
    shader_paired_transition_field_vector_noise,
} shader_paired_transition_field;

typedef enum shader_paired_transition_alpha : uint8_t {
    shader_paired_transition_alpha_premultiplied = 0U,
    shader_paired_transition_alpha_straight = 4U,
    shader_paired_transition_alpha_opaque = 8U,
} shader_paired_transition_alpha;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct shader_transition_uniforms {
    simd_float4 color;
    simd_float4 params;
    float progress;
    uint32_t mode;
    uint32_t edge;
    uint32_t rtl;
} shader_transition_uniforms;

typedef struct shader_paired_transition_uniforms {
    simd_float4 parameters;
    simd_float4 timing;
    simd_float4 from_rect;
    simd_float4 to_rect;
    simd_float4 tint;
    simd_float4 ground;
    simd_uint2 field_size;
    float progress;
    uint32_t taps;
    shader_paired_transition_field field;
    uint32_t seed;
    uint32_t invert;
    simd_uchar4 pixel_formats;
} shader_paired_transition_uniforms;

typedef struct shader_transition_shard {
    simd_float2 pivot;
    simd_float2 point;
    simd_float2 edge;
    simd_float2 velocity;
    float spin;
    float delay;
    simd_float2 opening;
} shader_transition_shard;

static_assert(sizeof(shader_paired_transition_field) == 4U);
static_assert(sizeof(shader_paired_transition_alpha) == 1U);
static_assert(sizeof(shader_transition_uniforms) == 48U && alignof(shader_transition_uniforms) == 16U);
static_assert(sizeof(shader_paired_transition_uniforms) == 128U && alignof(shader_paired_transition_uniforms) == 16U);
static_assert(sizeof(shader_transition_shard) == 48U && alignof(shader_transition_shard) == 8U);
