#pragma once

#ifdef __METAL_VERSION__
#include <simd/matrix_types.h>

#include <metal_stdlib>
#else
#include <simd/types.h>
#include <simd/vector_types.h>
#include <stdint.h>
#endif

#include "coverage.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { shader_ground_cover_capacity = 32, shader_ground_cover_most_patches = 1 << 16, shader_ground_cover_most_megafragments = 128000 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct shader_ground_species {
    simd_float4 tint;
    simd_float4x3 ink;
    simd_float2 height;
    simd_float2 lean;
    float droop;
    float most_droop;
    float half_width;
    float flexibility;
    float tint_spread;
    float cumulative_weight;
} shader_ground_species;

typedef struct shader_ground_cover {
    shader_coverage cover;
    simd_float4x4 clip;
    simd_float4 bounds;
    simd_float4 viewer;
    simd_float3 wind;
    simd_float2 gust_origin;
    simd_uint2 patches;
    uint32_t blades;
    uint32_t species;
    uint32_t rows;
    uint32_t seed;
    float clump;
    float sway;
    float thinning;
    float gust_wavelength;
    float gust_phase;
    float terrain_alignment;
    simd_float2 taper;
    float clustering;
    float distant_width;
    float reach;
} shader_ground_cover;

typedef struct shader_snow_cover {
    simd_float4 tint;
    simd_float3 sun;
    simd_float3 sky;
    simd_float3 light;
    simd_float2 slope;
    float amount;
    float grain;
    float height;
    float feather;
    float erosion;
    float shade;
    uint32_t seed;
    float sparkle;
    float sparkle_density;
    float occlusion;
    float relief;
    float sky_fill;
    float sparkle_scale;
} shader_snow_cover;

static_assert(sizeof(shader_ground_species) == 128U && alignof(shader_ground_species) == 16U);
static_assert(sizeof(shader_ground_cover) == 240U && alignof(shader_ground_cover) == 16U);
static_assert(sizeof(shader_snow_cover) == 128U && alignof(shader_snow_cover) == 16U);
