#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <simd/vector_types.h>
#include <stdint.h>
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum shader_glass_material : uint32_t {
    shader_glass_material_bk7 = 0U,
    shader_glass_material_crown = 1U,
    shader_glass_material_flint = 2U,
    shader_glass_material_diamond = 3U,
    shader_glass_material_water = 4U
} shader_glass_material;

typedef enum shader_rib_profile : uint32_t { shader_rib_profile_round = 0U, shader_rib_profile_parabolic = 1U, shader_rib_profile_flat = 2U } shader_rib_profile;

// --- [MODELS] --------------------------------------------------------------------------

// --- [SURFACES]

typedef struct shader_clear_glass {
    simd_float4 radii;
    shader_glass_material material;
    uint32_t continuous;
    float feather;
    float bend;
    float dispersion;
    float frost;
    float rim;
    float index;
    float specular;
} shader_clear_glass;

typedef struct shader_liquid_lens {
    simd_float2 center;
    simd_float2 band;
    shader_glass_material material;
    uint32_t continuous;
    float radius;
    float thickness;
    float index;
    float dispersion;
    float fresnel;
} shader_liquid_lens;

typedef struct shader_glass_bevel {
    simd_float2 strength;
    float radius;
    float width;
} shader_glass_bevel;

typedef struct shader_glass_relief {
    float depth;
    float smoothness;
    float bearing;
} shader_glass_relief;

typedef struct shader_fluted_glass {
    shader_rib_profile profile;
    float pitch;
    float depth;
    float diffusion;
    float bearing;
    float rim;
    float index;
    float legibility;
    float opacity;
} shader_fluted_glass;

// --- [LIQUIDS]

typedef struct shader_organic_glass {
    simd_float2 pointer;
    uint32_t pointed;
    float time;
    float smoothness;
    float droplet;
    float shadow;
    float refraction;
} shader_organic_glass;

typedef struct shader_liquid_drops {
    uint32_t count;
    float time;
    float radius;
    float orbit;
    float smoothness;
    float refraction;
} shader_liquid_drops;

typedef struct shader_jelly {
    float time;
    float thickness;
    float squash;
    float absorption;
} shader_jelly;

typedef struct shader_caustics {
    float drift;
    float scale;
    float amplitude;
    float gain;
} shader_caustics;

static_assert(sizeof(shader_glass_material) == 4U && alignof(shader_glass_material) == 4U);
static_assert(sizeof(shader_clear_glass) == 64U && alignof(shader_clear_glass) == 16U);
static_assert(sizeof(shader_liquid_lens) == 48U && alignof(shader_liquid_lens) == 8U);
static_assert(sizeof(shader_glass_bevel) == 16U && alignof(shader_glass_bevel) == 8U);
static_assert(sizeof(shader_glass_relief) == 12U && alignof(shader_glass_relief) == 4U);
static_assert(sizeof(shader_fluted_glass) == 36U && alignof(shader_fluted_glass) == 4U);
static_assert(sizeof(shader_organic_glass) == 32U && alignof(shader_organic_glass) == 8U);
static_assert(sizeof(shader_liquid_drops) == 24U && alignof(shader_liquid_drops) == 4U);
static_assert(sizeof(shader_jelly) == 16U && alignof(shader_jelly) == 4U);
static_assert(sizeof(shader_caustics) == 16U && alignof(shader_caustics) == 4U);
static_assert(sizeof(shader_rib_profile) == 4U && alignof(shader_rib_profile) == 4U);
