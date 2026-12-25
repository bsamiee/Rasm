#pragma once

#ifdef __METAL_VERSION__
#include <simd/matrix_types.h>

#include <metal_stdlib>
#else
#include <simd/types.h>
#include <simd/vector_types.h>
#include <stdint.h>
#endif

#include "../coverage.h"
#include "../../shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { shader_weather_maximum_layers = 8, shader_weather_maximum_planes = 4096, shader_weather_most_megacells = 30000 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct shader_weather {
    shader_scatter scatter;
    simd_float4 tint;
    simd_float3 camera;
    simd_float3 wind;
    simd_float2 view;
    float shutter;
    float gusts;
    float sway;
    float haze;
    uint32_t layers;
    float gust_rate;
    float trail_cells;
    float tail_width;
    float tail_opacity;
    float head_opacity;
    float trail_falloff;
    float edge_softness;
} shader_weather;

typedef struct shader_weather_frame {
    simd_float3x3 axes;
    float depth;
    float pitch;
    float angle;
    int32_t first;
    uint32_t planes;
    uint32_t layers;
} shader_weather_frame;

typedef struct shader_weather_plane {
    packed_float2 trail;
    packed_float2 travel;
    uint32_t key;
} shader_weather_plane;

static_assert(sizeof(shader_weather) == 608U && alignof(shader_weather) == 16U);
static_assert(sizeof(shader_weather_frame) == 80U && alignof(shader_weather_frame) == 16U);
static_assert(sizeof(shader_weather_plane) == 20U && alignof(shader_weather_plane) == 4U);
