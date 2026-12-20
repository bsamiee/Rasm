#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <simd/vector_types.h>
#include <stdint.h>
#endif

#include "graphics/shading/color.h"
#include "coverage.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

enum { shader_weather_maximum_layers = 8 };

// --- [MODELS] --------------------------------------------------------------------------

typedef struct shader_sky_camera {
    simd_float3 direction;
    float spread;
} shader_sky_camera;

typedef struct shader_sky_medium {
    simd_float3 ground;
    simd_float3 rayleigh;
    simd_float3 ozone;
    simd_float2 scale_heights;
    simd_float2 ozone_layer;
    simd_float2 aerosol;
    float planet_radius;
    float atmosphere_height;
    float aerosol_asymmetry;
} shader_sky_medium;

typedef struct shader_sky_air {
    shader_sky_medium medium;
    simd_float3 irradiance;
    simd_float3 sun;
    float altitude;
    float solar_radius;
    uint32_t samples;
} shader_sky_air;

typedef struct shader_clear_sky {
    shader_sky_camera camera;
    simd_float3 sun;
    simd_float3 solar_radiance;
    float exposure;
    metal_display_encoding encoding;
    float solar_radius;
    float limb_darkening;
    float observer_radius;
    float output_limit;
} shader_clear_sky;

typedef struct shader_clouds {
    shader_sky_camera camera;
    simd_float2 base;
    simd_float2 travel;
    float coverage;
    float density;
    float turbulence;
    float reach;
    float history;
    uint32_t steps;
    uint32_t seed;
    float erosion;
    float jitter;
    uint32_t shadow_steps;
    simd_float4 profile;
    simd_float2 history_offset;
    float history_rejection;
    float scattering_albedo;
    simd_float3 phase;
} shader_clouds;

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

static_assert(sizeof(shader_sky_camera) == 32U && alignof(shader_sky_camera) == 16U);
static_assert(sizeof(shader_sky_medium) == 96U && alignof(shader_sky_medium) == 16U);
static_assert(sizeof(shader_sky_air) == 144U && alignof(shader_sky_air) == 16U);
static_assert(sizeof(shader_clear_sky) == 96U && alignof(shader_clear_sky) == 16U);
static_assert(sizeof(shader_clouds) == 144U && alignof(shader_clouds) == 16U);
static_assert(sizeof(shader_weather) == 384U && alignof(shader_weather) == 16U);
