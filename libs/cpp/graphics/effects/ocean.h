#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <simd/vector_types.h>
#include <stdint.h>
#endif

#include "graphics/shading/color.h"
#include "atmosphere.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

enum { shader_ocean_bands = 3, shader_ocean_wave_maps_per_band = 2, shader_ocean_fft_radix = 16 };

// --- [MODELS] --------------------------------------------------------------------------

typedef struct shader_ocean_spectrum {
    simd_float3 sizes;
    simd_float2 wind;
    float fetch;
    float depth;
    float minimum_wind_speed;
    float peak_enhancement;
    float directional_spread;
    float isotropic_share;
    uint32_t seed;
} shader_ocean_spectrum;

typedef struct shader_ocean_evolution {
    simd_float3 sizes;
    simd_float2 time;
    float depth;
    float choppiness;
} shader_ocean_evolution;

typedef struct shader_ocean_foam {
    simd_float3 sizes;
    simd_float2 displacement;
    simd_float2 breaking;
    float retention;
} shader_ocean_foam;

typedef struct shader_ocean_surface {
    shader_sky_camera camera;
    simd_float3 sizes;
    simd_float3 observer;
    simd_float3 sun;
    simd_float3 water;
    simd_float3 foam;
    simd_float3 absorption;
    simd_float2 breaking;
    float sunlight;
    float foam_coverage;
    float roughness;
    float refractive_index;
    float depth;
    float horizon;
    metal_display_encoding encoding;
} shader_ocean_surface;

static_assert(sizeof(shader_ocean_spectrum) == 64U && alignof(shader_ocean_spectrum) == 16U);
static_assert(sizeof(shader_ocean_evolution) == 32U && alignof(shader_ocean_evolution) == 16U);
static_assert(sizeof(shader_ocean_foam) == 48U && alignof(shader_ocean_foam) == 16U);
static_assert(sizeof(shader_ocean_surface) == 176U && alignof(shader_ocean_surface) == 16U);
