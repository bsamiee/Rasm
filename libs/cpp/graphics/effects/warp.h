#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <simd/vector_types.h>
#include <stdint.h>
#endif

#include "../shading/distortion.h"
#include "../shading/hash.h"
#include "../shading/noise.h"
#include "../shading/primitives.h"
#include "../shading/projections.h"
#include "coverage.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

enum { shader_ripple_capacity = 8 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum shader_sort_metric : uint32_t { shader_sort_metric_luma, shader_sort_metric_hue, shader_sort_metric_saturation } shader_sort_metric;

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
    shader_varying amplitude;
    metal_noise_source_parameters source;
    metal_seed_parameters seed;
    float vertical;
} shader_heat_haze;

typedef struct shader_lens_warp {
    metal_lens_distortion_parameters lens;
    packed_float2 center;
    packed_float2 scale;
    uint32_t inverse;
} shader_lens_warp;

typedef struct shader_panorama {
    metal_projection_parameters output;
    metal_projection_parameters input;
    metal_packed_quaternion turn;
} shader_panorama;

typedef struct shader_edge_curl {
    float band;
    float curl;
    float pinch;
} shader_edge_curl;

typedef struct shader_liquify {
    simd_float2 center;
    simd_float2 travel;
    float radius;
    float pressure;
    float turn;
    float falloff;
} shader_liquify;

typedef struct shader_mesh_warp {
    simd_float2 offset;
    float bulge;
    float twist;
} shader_mesh_warp;

typedef struct shader_displacement {
    shader_coverage map;
    simd_float2 strength;
    float radius;
    uint32_t photographic;
} shader_displacement;

typedef struct shader_emboss {
    simd_float2 facing;
    float strength;
    float gray;
    float radius;
    float midpoint;
} shader_emboss;

typedef struct shader_pixel_sort {
    metal_seed_parameters seed;
    uint32_t vertical;
    float low;
    float high;
    float jitter;
    uint32_t span;
    uint32_t descending;
    shader_sort_metric metric;
} shader_pixel_sort;

static_assert(sizeof(shader_sort_metric) == 4U && alignof(shader_sort_metric) == 4U);
static_assert(sizeof(shader_ripple_wave) == 32U && alignof(shader_ripple_wave) == 8U);
static_assert(sizeof(shader_ripple) == 264U && alignof(shader_ripple) == 8U);
static_assert(sizeof(shader_heat_haze) == 192U && alignof(shader_heat_haze) == 16U);
static_assert(sizeof(shader_lens_warp) == 44U && alignof(shader_lens_warp) == 4U);
static_assert(sizeof(shader_panorama) == 192U && alignof(shader_panorama) == 4U);
static_assert(sizeof(shader_edge_curl) == 12U && alignof(shader_edge_curl) == 4U);
static_assert(sizeof(shader_liquify) == 32U && alignof(shader_liquify) == 8U);
static_assert(sizeof(shader_mesh_warp) == 16U && alignof(shader_mesh_warp) == 8U);
static_assert(sizeof(shader_displacement) == 64U && alignof(shader_displacement) == 16U);
static_assert(sizeof(shader_emboss) == 24U && alignof(shader_emboss) == 8U);
static_assert(sizeof(shader_pixel_sort) == 40U && alignof(shader_pixel_sort) == 4U);
