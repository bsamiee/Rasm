#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <simd/vector_types.h>
#include <stdint.h>
#endif

#include "../shading/optics.h"
#include "coverage.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum shader_rib_profile : uint32_t { shader_rib_profile_round = 0U, shader_rib_profile_parabolic = 1U, shader_rib_profile_flat = 2U } shader_rib_profile;

// --- [MODELS] --------------------------------------------------------------------------

// --- [SURFACES]

typedef struct shader_clear_glass {
    simd_float4 radii;
    simd_float4 reflection;
    simd_float4 transmission;
    metal_optical_material material;
    uint32_t continuous;
    float feather;
    float bend;
    float dispersion;
    float frost;
    float rim;
    float index;
    float specular;
    float dome;
} shader_clear_glass;

typedef struct shader_liquid_lens {
    simd_float4 reflection;
    simd_float4 transmission;
    simd_float2 center;
    simd_float2 band;
    metal_optical_material material;
    uint32_t continuous;
    float radius;
    float thickness;
    float index;
    float dispersion;
    float fresnel;
    float dome;
} shader_liquid_lens;

typedef struct shader_glass_bevel {
    simd_float4 direction;
    simd_float2 strength;
    float radius;
    float width;
} shader_glass_bevel;

typedef struct shader_glass_relief {
    shader_coverage field;
    float depth;
    float smoothness;
    float bearing;
    float index;
    float dispersion;
    uint32_t from_alpha;
} shader_glass_relief;

typedef struct shader_fluted_glass {
    simd_float4 reflection;
    simd_float2 across;
    simd_float2 contrast;
    simd_float2 reflectance;
    shader_rib_profile profile;
    float pitch;
    float depth;
    float diffusion;
    float phase;
    float rim;
    float index;
    float legibility;
    float opacity;
    float cross_blur;
    float valley;
    float shoulder;
} shader_fluted_glass;

// --- [LIQUIDS]

typedef struct shader_organic_glass {
    simd_float4 reflection;
    simd_float2 center;
    float footprint;
    float corner;
    float smoothness;
    float droplet;
    float shadow;
    float refraction;
} shader_organic_glass;

typedef struct shader_liquid_drops {
    simd_float4 reflection;
    shader_varying density;
    simd_float2 phase;
    uint32_t count;
    uint32_t seed;
    float radius;
    float orbit;
    float smoothness;
    float refraction;
} shader_liquid_drops;

typedef struct shader_glass_drops {
    shader_scatter drops;
    simd_float4 reflection;
    float depth;
    float index;
    float softness;
    float rim;
} shader_glass_drops;

typedef struct shader_jelly {
    simd_float4 reflection;
    simd_float2 phase;
    float frequency;
    float swell;
    float thickness;
    float squash;
    float absorption;
    float edge;
    float footprint;
} shader_jelly;

typedef struct shader_caustics {
    simd_float4 across;
    simd_float4 down;
    simd_float4 phase;
    simd_float4 distance;
    float focusing;
} shader_caustics;

static_assert(sizeof(shader_clear_glass) == 96U && alignof(shader_clear_glass) == 16U);
static_assert(sizeof(shader_liquid_lens) == 80U && alignof(shader_liquid_lens) == 16U);
static_assert(sizeof(shader_glass_bevel) == 32U && alignof(shader_glass_bevel) == 16U);
static_assert(sizeof(shader_glass_relief) == 80U && alignof(shader_glass_relief) == 16U);
static_assert(sizeof(shader_fluted_glass) == 96U && alignof(shader_fluted_glass) == 16U);
static_assert(sizeof(shader_organic_glass) == 48U && alignof(shader_organic_glass) == 16U);
static_assert(sizeof(shader_liquid_drops) == 112U && alignof(shader_liquid_drops) == 16U);
static_assert(sizeof(shader_glass_drops) == 304U && alignof(shader_glass_drops) == 16U);
static_assert(sizeof(shader_jelly) == 64U && alignof(shader_jelly) == 16U);
static_assert(sizeof(shader_caustics) == 80U && alignof(shader_caustics) == 16U);
static_assert(sizeof(shader_rib_profile) == 4U && alignof(shader_rib_profile) == 4U);
