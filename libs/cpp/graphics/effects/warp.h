#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <simd/vector_types.h>
#include <stdint.h>
#endif

#include "coverage.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { shader_ripple_most_waves = 64 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) shader_sort_metric : uint32_t { shader_sort_metric_luma, shader_sort_metric_hue, shader_sort_metric_saturation } shader_sort_metric;

enum : uint32_t { shader_pixel_sort_view_run = 1024U };

typedef struct shader_ripple {
    uint32_t count;
    uint32_t pinned MEANING("1 holds the edges of the picture still, 0 lets them ride the waves");
} shader_ripple;

typedef struct shader_ripple_wave {
    simd_float2 origin;
    float elapsed;
    float crest;
    float amplitude;
    float frequency;
    float speed;
    float decay;
} shader_ripple_wave;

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

static_assert(sizeof(shader_ripple) == 8U && alignof(shader_ripple) == 4U);
static_assert(sizeof(shader_ripple_wave) == 32U && alignof(shader_ripple_wave) == 8U);
static_assert(sizeof(shader_displacement) == 64U && alignof(shader_displacement) == 16U);
static_assert(sizeof(shader_emboss) == 24U && alignof(shader_emboss) == 8U);
static_assert(sizeof(shader_pixel_sort) == 40U && alignof(shader_pixel_sort) == 4U);
