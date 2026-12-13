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

static_assert(sizeof(shader_paired_transition_field) == 4U, "shader_paired_transition_field size");
static_assert(sizeof(shader_paired_transition_alpha) == 1U, "shader_paired_transition_alpha size");

static_assert(sizeof(shader_transition_uniforms) == 48U, "shader_transition_uniforms size");
static_assert(alignof(shader_transition_uniforms) == 16U, "shader_transition_uniforms alignment");
static_assert(__builtin_offsetof(shader_transition_uniforms, color) == 0U, "shader_transition_uniforms.color offset");
static_assert(__builtin_offsetof(shader_transition_uniforms, params) == 16U, "shader_transition_uniforms.params offset");
static_assert(__builtin_offsetof(shader_transition_uniforms, progress) == 32U, "shader_transition_uniforms.progress offset");
static_assert(__builtin_offsetof(shader_transition_uniforms, mode) == 36U, "shader_transition_uniforms.mode offset");
static_assert(__builtin_offsetof(shader_transition_uniforms, edge) == 40U, "shader_transition_uniforms.edge offset");
static_assert(__builtin_offsetof(shader_transition_uniforms, rtl) == 44U, "shader_transition_uniforms.rtl offset");

static_assert(sizeof(shader_paired_transition_uniforms) == 128U, "shader_paired_transition_uniforms size");
static_assert(alignof(shader_paired_transition_uniforms) == 16U, "shader_paired_transition_uniforms alignment");
static_assert(__builtin_offsetof(shader_paired_transition_uniforms, parameters) == 0U, "shader_paired_transition_uniforms.parameters offset");
static_assert(__builtin_offsetof(shader_paired_transition_uniforms, timing) == 16U, "shader_paired_transition_uniforms.timing offset");
static_assert(__builtin_offsetof(shader_paired_transition_uniforms, from_rect) == 32U, "shader_paired_transition_uniforms.from_rect offset");
static_assert(__builtin_offsetof(shader_paired_transition_uniforms, to_rect) == 48U, "shader_paired_transition_uniforms.to_rect offset");
static_assert(__builtin_offsetof(shader_paired_transition_uniforms, tint) == 64U, "shader_paired_transition_uniforms.tint offset");
static_assert(__builtin_offsetof(shader_paired_transition_uniforms, ground) == 80U, "shader_paired_transition_uniforms.ground offset");
static_assert(__builtin_offsetof(shader_paired_transition_uniforms, field_size) == 96U, "shader_paired_transition_uniforms.field_size offset");
static_assert(__builtin_offsetof(shader_paired_transition_uniforms, progress) == 104U, "shader_paired_transition_uniforms.progress offset");
static_assert(__builtin_offsetof(shader_paired_transition_uniforms, taps) == 108U, "shader_paired_transition_uniforms.taps offset");
static_assert(__builtin_offsetof(shader_paired_transition_uniforms, field) == 112U, "shader_paired_transition_uniforms.field offset");
static_assert(__builtin_offsetof(shader_paired_transition_uniforms, seed) == 116U, "shader_paired_transition_uniforms.seed offset");
static_assert(__builtin_offsetof(shader_paired_transition_uniforms, invert) == 120U, "shader_paired_transition_uniforms.invert offset");
static_assert(__builtin_offsetof(shader_paired_transition_uniforms, pixel_formats) == 124U, "shader_paired_transition_uniforms.pixel_formats offset");

static_assert(sizeof(shader_transition_shard) == 48U, "shader_transition_shard size");
static_assert(alignof(shader_transition_shard) == 8U, "shader_transition_shard alignment");
static_assert(__builtin_offsetof(shader_transition_shard, pivot) == 0U, "shader_transition_shard.pivot offset");
static_assert(__builtin_offsetof(shader_transition_shard, point) == 8U, "shader_transition_shard.point offset");
static_assert(__builtin_offsetof(shader_transition_shard, edge) == 16U, "shader_transition_shard.edge offset");
static_assert(__builtin_offsetof(shader_transition_shard, velocity) == 24U, "shader_transition_shard.velocity offset");
static_assert(__builtin_offsetof(shader_transition_shard, spin) == 32U, "shader_transition_shard.spin offset");
static_assert(__builtin_offsetof(shader_transition_shard, delay) == 36U, "shader_transition_shard.delay offset");
static_assert(__builtin_offsetof(shader_transition_shard, opening) == 40U, "shader_transition_shard.opening offset");
