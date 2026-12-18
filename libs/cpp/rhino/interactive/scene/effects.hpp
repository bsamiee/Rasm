#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <simd/vector_types.h>

#include "graphics/shading/primitives.h"
#endif

#ifndef __METAL_VERSION__
extern "C" {
#endif

// --- [TYPES] ---------------------------------------------------------------------------

enum Gradient_mode : uint32_t { gradient_mode_linear, gradient_mode_radial };

enum Inset_annotations : uint32_t { inset_annotations_none, inset_annotations_top_down, inset_annotations_bottom_up };

// --- [MODELS] --------------------------------------------------------------------------

struct Surface_vertex {
    packed_float4 clip;
    packed_float3 world;
    packed_float2 plane;
};

struct Stroke_vertex {
    simd_float4 clip;
    packed_float3 coord;
    float distance;
};

struct Gradient_stop {
    packed_float4 color;
    float position;
};

struct Stroke_uniforms {
    packed_float4 color;
    float dash_on;
    float dash_cycle;
    float repeat;
    uint32_t stop_count;
    Gradient_mode mode;
};

struct Burst_uniforms {
    simd_float2 center;
    simd_float2 extent;
    uint32_t seed;
    float progress;
    float weight;
};

struct Inset_uniforms {
    simd_float4 ink;
    simd_float4 rim;
    simd_float4 halo;
    simd_float4 wash;
    simd_float2 center;
    simd_float2 texel;
    float radius;
    float width;
    float spread;
    float opacity;
    uint32_t nearest;
    float ruler;
    float baseline;
    float weight;
    uint32_t clip_count;
    uint32_t associated_alpha;
    uint32_t opaque;
    Inset_annotations annotations;
};

static_assert(sizeof(Gradient_mode) == 4U && alignof(Gradient_mode) == 4U);
static_assert(sizeof(Surface_vertex) == 36U && alignof(Surface_vertex) == 4U);
static_assert(__builtin_offsetof(Surface_vertex, clip) == 0U);
static_assert(__builtin_offsetof(Surface_vertex, world) == 16U);
static_assert(__builtin_offsetof(Surface_vertex, plane) == 28U);
static_assert(sizeof(Stroke_vertex) == 32U && alignof(Stroke_vertex) == 16U);
static_assert(__builtin_offsetof(Stroke_vertex, clip) == 0U);
static_assert(__builtin_offsetof(Stroke_vertex, coord) == 16U);
static_assert(__builtin_offsetof(Stroke_vertex, distance) == 28U);
static_assert(sizeof(Gradient_stop) == 20U && alignof(Gradient_stop) == 4U);
static_assert(__builtin_offsetof(Gradient_stop, color) == 0U);
static_assert(__builtin_offsetof(Gradient_stop, position) == 16U);
static_assert(sizeof(Stroke_uniforms) == 36U && alignof(Stroke_uniforms) == 4U);
static_assert(__builtin_offsetof(Stroke_uniforms, color) == 0U);
static_assert(__builtin_offsetof(Stroke_uniforms, dash_on) == 16U);
static_assert(__builtin_offsetof(Stroke_uniforms, dash_cycle) == 20U);
static_assert(__builtin_offsetof(Stroke_uniforms, repeat) == 24U);
static_assert(__builtin_offsetof(Stroke_uniforms, stop_count) == 28U);
static_assert(__builtin_offsetof(Stroke_uniforms, mode) == 32U);
static_assert(sizeof(Burst_uniforms) == 32U && alignof(Burst_uniforms) == 8U);
static_assert(__builtin_offsetof(Burst_uniforms, center) == 0U);
static_assert(__builtin_offsetof(Burst_uniforms, extent) == 8U);
static_assert(__builtin_offsetof(Burst_uniforms, seed) == 16U);
static_assert(__builtin_offsetof(Burst_uniforms, progress) == 20U);
static_assert(__builtin_offsetof(Burst_uniforms, weight) == 24U);
static_assert(sizeof(Inset_uniforms) == 128U && alignof(Inset_uniforms) == 16U);
static_assert(__builtin_offsetof(Inset_uniforms, ink) == 0U);
static_assert(__builtin_offsetof(Inset_uniforms, rim) == 16U);
static_assert(__builtin_offsetof(Inset_uniforms, halo) == 32U);
static_assert(__builtin_offsetof(Inset_uniforms, wash) == 48U);
static_assert(__builtin_offsetof(Inset_uniforms, center) == 64U);
static_assert(__builtin_offsetof(Inset_uniforms, texel) == 72U);
static_assert(__builtin_offsetof(Inset_uniforms, radius) == 80U);
static_assert(__builtin_offsetof(Inset_uniforms, width) == 84U);
static_assert(__builtin_offsetof(Inset_uniforms, spread) == 88U);
static_assert(__builtin_offsetof(Inset_uniforms, opacity) == 92U);
static_assert(__builtin_offsetof(Inset_uniforms, nearest) == 96U);
static_assert(__builtin_offsetof(Inset_uniforms, ruler) == 100U);
static_assert(__builtin_offsetof(Inset_uniforms, baseline) == 104U);
static_assert(__builtin_offsetof(Inset_uniforms, weight) == 108U);
static_assert(__builtin_offsetof(Inset_uniforms, clip_count) == 112U);
static_assert(__builtin_offsetof(Inset_uniforms, associated_alpha) == 116U);
static_assert(__builtin_offsetof(Inset_uniforms, opaque) == 120U);
static_assert(__builtin_offsetof(Inset_uniforms, annotations) == 124U);

#ifndef __METAL_VERSION__
}
#endif
