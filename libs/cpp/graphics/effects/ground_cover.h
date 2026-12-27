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
#include "graphics/shading/parameter.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { shader_ground_cover_capacity = 32, shader_ground_cover_most_patches = 1U << 16U, shader_ground_cover_most_megafragments = 128000 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct shader_ground_species {
    simd_float4 tint MEANING("Color the species was given, before light");
    simd_float4x3 ink MEANING("Lit color at the root, along the blade and at its tip");
    simd_float2 height PARAMETER("m", 0.0F, 100.0F, "Shortest and tallest plant") USUAL(0.02F, 1.0F);
    simd_float2 lean PARAMETER("1", -4.0F, 4.0F, "Least and most sideways reach for each meter of height") USUAL(0.0F, 0.6F);
    float droop PARAMETER("1", 0.0F, 4.0F, "Height a tip loses for each meter it bends") USUAL(0.0F, 0.5F);
    float most_droop PARAMETER("1", 0.0F, 1.0F, "Largest such loss as a share of the height");
    float half_width PARAMETER("m", 0.0F, 1.0F, "Half the width of a blade at its root") USUAL(0.001F, 0.01F);
    float flexibility PARAMETER("1", 0.0F, 4.0F, "Bend for each unit of wind");
    float tint_spread PARAMETER("1", 0.0F, 1.0F, "Largest change of brightness from blade to blade") USUAL(0.0F, 0.3F);
    float cumulative_weight MEANING("Share of plants of this species and all before it");
} shader_ground_species;

typedef struct shader_ground_cover {
    shader_coverage cover MEANING("Where plants stand, by share");
    simd_float4x4 clip MEANING("World to clip space");
    simd_float2 corner MEANING("Least corner of the field along x and z, in meters");
    simd_float2 area MEANING("Sides of the field along x and z, in meters");
    packed_float3 eye;
    float detail_distance PARAMETER("m", 0.0F, INFINITY, "Distance at which plants are thinnest and widest");
    simd_float3 wind MEANING("Sideways push for each meter of height");
    simd_float2 gust_origin MEANING("Meters the gusts have moved along x and z");
    simd_uint2 patches;
    uint32_t blades MEANING("Places for a plant in one patch");
    uint32_t species;
    uint32_t rows MEANING("Rows those places stand in");
    uint32_t seed;
    float clump PARAMETER("m", 0.0F, 1000.0F, "Size of the clumps plants gather in");
    float sway PARAMETER("1", 0.0F, 1.0F, "Share of the wind that blows between gusts");
    float thinning PARAMETER("1", 0.0F, 1.0F, "Share of plants left out far away");
    float gust_wavelength PARAMETER("m", 0.01F, 1000.0F, "Size of a gust") USUAL(1.0F, 30.0F);
    float gust_phase MEANING("Turns the gusts have changed by");
    float terrain_alignment PARAMETER("1", 0.0F, 1.0F, "0 grows plants straight up, 1 away from the slope");
    simd_float2 taper PARAMETER("1", 0.0F, 1.0F, "Width along the blade and at the tip, over that at the root");
    float clustering PARAMETER("1", 0.0F, 1.0F, "Share of plants the gaps between clumps lose");
    float distant_width PARAMETER("1", 1.0F, 16.0F, "Growth in width far away, which makes up for plants left out");
    float reach PARAMETER("m", 0.0F, 100.0F, "Farthest a plant grows and bends out of its patch");
} shader_ground_cover;

typedef struct shader_snow_cover {
    simd_float4 tint;
    simd_float3 sun;
    simd_float3 sky;
    simd_float3 light;
    simd_float2 slope PARAMETER("1", 0.0F, 1.0F, "Upward part of the normal where snow starts to hold, and where it holds whole");
    float amount PARAMETER("1", 0.0F, 1.0F, "Share of the ground covered");
    float grain PARAMETER("1/m", 0.0F, 1000.0F, "Drifts for each meter");
    float height MEANING("Height in meters below which snow melts");
    float feather PARAMETER("m", 0.0F, 10000.0F, "Distance over which that limit fades");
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
