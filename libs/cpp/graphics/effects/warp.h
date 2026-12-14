#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <simd/vector_types.h>
#include <stdint.h>
#endif

// --- [CONSTANTS] -----------------------------------------------------------------------

enum {
    shader_ripple_capacity = 8,
};

// --- [MODELS] --------------------------------------------------------------------------

typedef struct shader_ripple_wave {
    simd_float2 origin;
    float elapsed;
    float crest;
    float amplitude;
    float frequency;
    float speed;
    float decay;
} shader_ripple_wave;

typedef struct shader_ripple {
    shader_ripple_wave waves[shader_ripple_capacity];
    uint32_t count;
} shader_ripple;

typedef struct shader_heat_haze {
    float amplitude;
    float frequency;
    float rise;
    uint32_t seed;
} shader_heat_haze;

typedef struct shader_lens_warp {
    float k1;
    float k2;
    float k3;
    float p1;
    float p2;
    float zoom;
} shader_lens_warp;

typedef struct shader_projection_warp {
    simd_float2 tilt;
    float zoom;
} shader_projection_warp;

typedef struct shader_edge_curl {
    float band;
    float curl;
} shader_edge_curl;

typedef struct shader_liquify {
    simd_float2 center;
    simd_float2 motion;
    float radius;
    float strength;
} shader_liquify;

typedef struct shader_wave_warp {
    float frequency;
    float phase;
    float amplitude;
    float damping;
} shader_wave_warp;

typedef struct shader_mesh_warp {
    simd_float2 offset;
    float bulge;
    float twist;
} shader_mesh_warp;

typedef struct shader_displacement {
    float strength;
} shader_displacement;

typedef struct shader_emboss {
    simd_float2 facing;
    float strength;
    float gray;
} shader_emboss;

typedef struct shader_pixel_sort {
    simd_float2 axis;
    float low;
    float high;
    float pitch;
} shader_pixel_sort;

static_assert(sizeof(shader_ripple_wave) == 32U && alignof(shader_ripple_wave) == 8U);
static_assert(sizeof(shader_ripple) == 264U && alignof(shader_ripple) == 8U);
static_assert(sizeof(shader_heat_haze) == 16U && alignof(shader_heat_haze) == 4U);
static_assert(sizeof(shader_lens_warp) == 24U && alignof(shader_lens_warp) == 4U);
static_assert(sizeof(shader_projection_warp) == 16U && alignof(shader_projection_warp) == 8U);
static_assert(sizeof(shader_edge_curl) == 8U && alignof(shader_edge_curl) == 4U);
static_assert(sizeof(shader_liquify) == 24U && alignof(shader_liquify) == 8U);
static_assert(sizeof(shader_wave_warp) == 16U && alignof(shader_wave_warp) == 4U);
static_assert(sizeof(shader_mesh_warp) == 16U && alignof(shader_mesh_warp) == 8U);
static_assert(sizeof(shader_displacement) == 4U && alignof(shader_displacement) == 4U);
static_assert(sizeof(shader_emboss) == 16U && alignof(shader_emboss) == 8U);
static_assert(sizeof(shader_pixel_sort) == 24U && alignof(shader_pixel_sort) == 8U);
