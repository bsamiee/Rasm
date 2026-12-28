#pragma once

#ifdef __METAL_VERSION__
#include <simd/matrix_types.h>

#include <metal_stdlib>
#else
#include <simd/types.h>
#include <simd/vector_types.h>
#include <stdint.h>
#endif

#include "graphics/effects/coverage.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/fields/scatter.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { shader_weather_maximum_layers = 8, shader_weather_maximum_planes = 4096, shader_weather_most_visits = 640, shader_weather_most_megacells = 30000 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct shader_weather {
    shader_coverage density;
    shader_coverage size;
    metal_scatter_parameters elements MEANING("Drops or flakes of one sheet, in meters");
    simd_float4 tint MEANING("Light a drop sends on, and its cover");
    simd_float3 camera;
    simd_float3 wind MEANING("Velocity of what falls, in m/s");
    float nearest PARAMETER("m", 0.0F, 10000.0F, "Distance of the first sheet");
    float farthest PARAMETER("m", 0.0F, 10000.0F, "Distance of the last sheet");
    float shutter PARAMETER("s", 0.0F, 1.0F, "Time the picture is exposed, which draws a drop as a streak") USUAL(0.002F, 0.03F);
    float gusts PARAMETER("1", 0.0F, 10.0F, "Sideways swing of a sheet over its distance to the next");
    float sway PARAMETER("m", 0.0F, 10.0F, "Sideways swing of a flake");
    float haze PARAMETER("1/m", 0.0F, 10.0F, "Light lost to drops too small to see along a meter");
    uint32_t layers;
    float gust_rate PARAMETER("Hz", -1.0F, 100.0F, "Swings a second. Below zero follows the wind");
    float trail_cells PARAMETER("1", 0.0F, 32.0F, "Longest streak in cells of its sheet");
    float tail_width PARAMETER("1", 0.0F, 1.0F, "Width of a streak at its end over that at its head");
    float tail_opacity PARAMETER("1", 0.0F, 1.0F, "Cover at the end of a streak");
    float head_opacity PARAMETER("1", 0.0F, 1.0F, "Cover at its head");
    float trail_falloff PARAMETER("1", 0.0F, 16.0F, "Power by which cover grows toward the head");
    float edge_softness PARAMETER("1", 0.0F, 1.0F, "Share of the radius over which the rim fades");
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

static_assert(sizeof(shader_weather) == 512U && alignof(shader_weather) == 16U);
static_assert(sizeof(shader_weather_frame) == 80U && alignof(shader_weather_frame) == 16U);
static_assert(sizeof(shader_weather_plane) == 20U && alignof(shader_weather_plane) == 4U);
