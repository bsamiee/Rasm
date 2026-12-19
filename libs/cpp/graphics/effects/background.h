#pragma once

#ifdef __METAL_VERSION__
#include <simd/matrix_types.h>

#include <metal_stdlib>
#else
#include <simd/types.h>
#include <simd/vector_types.h>
#include <stdint.h>
#endif

#include "../shading/color.h"
#include "coverage.h"

// --- [MODELS] --------------------------------------------------------------------------

// --- [BACKDROPS]

typedef struct shader_color_point {
    simd_float2 position;
    float lightness;
    float chroma;
    float turn;
    float opacity;
} shader_color_point;

typedef struct shader_color_field {
    float falloff;
    float grain;
    float hue;
    uint32_t points;
    uint32_t seed;
} shader_color_field;

typedef struct shader_girih {
    simd_float4 ground;
    simd_float4 upper;
    simd_float4 lower;
    float size;
    float contact;
    float width;
    float gap;
    float weave;
    float relief;
    uint32_t sides;
} shader_girih;

typedef struct shader_studio {
    simd_float4 wall;
    simd_float4 floor;
    simd_float2 pool;
    float horizon;
    float curve;
    float radius;
    float contact;
    float flattening;
    float spread;
    float blend;
    float grain;
} shader_studio;

typedef struct shader_aurora {
    simd_float4 sky;
    simd_float4 lower;
    simd_float4 upper;
    float altitude;
    float height;
    float folds;
    float intensity;
    float phase;
    uint32_t seed;
    simd_float2 hem;
    float spacing;
    float noise;
    float ripple;
    float drift;
    float attenuation;
    uint32_t curtains;
} shader_aurora;

typedef struct shader_silk {
    simd_float4 shadow;
    simd_float4 light;
    float scale;
    float angle;
    float folds;
    float sheen;
    float highlight;
    float phase;
    uint32_t seed;
    simd_float4 lamp;
    simd_float2 noise;
    float roughness;
    float anisotropy;
    float ambient;
    float limit;
} shader_silk;

typedef struct shader_threads {
    simd_float4 ground;
    simd_float4 lower;
    simd_float4 upper;
    float spread;
    float amplitude;
    float width;
    float center;
    float intensity;
    float phase;
    uint32_t strands;
    uint32_t seed;
    float sway;
    float core;
    float halo;
    float halo_width;
} shader_threads;

typedef struct shader_hex_wave {
    simd_float2 origin;
    float elapsed;
    float strength;
} shader_hex_wave;

typedef struct shader_hex_pulse {
    simd_float4 ground;
    simd_float4 active;
    float size;
    float speed;
    float decay;
    float gap;
    float resting;
    uint32_t waves;
    float attack;
} shader_hex_pulse;

typedef struct shader_truchet {
    simd_float4 ground;
    simd_float4 path;
    float cell;
    float width;
    float phase;
    float bands;
    float crossings;
    float gap;
    uint32_t seed;
    float contrast;
    float bevel;
} shader_truchet;

typedef struct shader_ridges {
    simd_float4 sky;
    simd_float4 terrain;
    float roughness;
    float haze;
    float frequency;
    float sun;
    float travel;
    uint32_t layers;
    uint32_t seed;
    float horizon;
    float rise;
    float relief;
    float parallax;
    float shade;
    float crest_width;
    float crest_gain;
} shader_ridges;

// --- [SKY]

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
    simd_float4 profile;
    simd_float2 history_offset;
    float history_rejection;
    float scattering_albedo;
    simd_float3 phase;
    uint32_t shadow_steps;
} shader_clouds;

enum { shader_ground_cover_capacity = 32 };

typedef struct shader_ground_species {
    simd_float2 height;
    float half_width;
    float flexibility;
    simd_float4 tint;
    simd_float4 root;
    simd_float4 tip;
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
} shader_ground_cover;

enum { shader_weather_maximum_layers = 8 };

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
    uint32_t reserved;
} shader_snow_cover;

enum { shader_ocean_bands = 3, shader_ocean_wave_maps_per_band = 2, shader_ocean_fft_radix = 16 };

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

static_assert(sizeof(shader_color_point) == 24U && alignof(shader_color_point) == 8U);
static_assert(sizeof(shader_color_field) == 20U && alignof(shader_color_field) == 4U);
static_assert(sizeof(shader_girih) == 80U && alignof(shader_girih) == 16U);
static_assert(sizeof(shader_studio) == 80U && alignof(shader_studio) == 16U);
static_assert(sizeof(shader_aurora) == 112U && alignof(shader_aurora) == 16U);
static_assert(sizeof(shader_silk) == 112U && alignof(shader_silk) == 16U);
static_assert(sizeof(shader_threads) == 96U && alignof(shader_threads) == 16U);
static_assert(sizeof(shader_hex_wave) == 16U && alignof(shader_hex_wave) == 8U);
static_assert(sizeof(shader_hex_pulse) == 64U && alignof(shader_hex_pulse) == 16U);
static_assert(sizeof(shader_truchet) == 80U && alignof(shader_truchet) == 16U);
static_assert(sizeof(shader_ridges) == 96U && alignof(shader_ridges) == 16U);
static_assert(sizeof(shader_sky_camera) == 32U && alignof(shader_sky_camera) == 16U);
static_assert(sizeof(shader_sky_medium) == 96U && alignof(shader_sky_medium) == 16U);
static_assert(sizeof(shader_sky_air) == 144U && alignof(shader_sky_air) == 16U);
static_assert(sizeof(shader_clear_sky) == 96U && alignof(shader_clear_sky) == 16U);
static_assert(sizeof(shader_clouds) == 160U && alignof(shader_clouds) == 16U);
static_assert(sizeof(shader_ground_species) == 80U && alignof(shader_ground_species) == 16U);
static_assert(sizeof(shader_ground_cover) == 240U && alignof(shader_ground_cover) == 16U);
static_assert(sizeof(shader_weather) == 384U && alignof(shader_weather) == 16U);
static_assert(sizeof(shader_snow_cover) == 128U && alignof(shader_snow_cover) == 16U);
static_assert(sizeof(shader_ocean_spectrum) == 64U && alignof(shader_ocean_spectrum) == 16U);
static_assert(sizeof(shader_ocean_evolution) == 32U && alignof(shader_ocean_evolution) == 16U);
static_assert(sizeof(shader_ocean_foam) == 48U && alignof(shader_ocean_foam) == 16U);
static_assert(sizeof(shader_ocean_surface) == 176U && alignof(shader_ocean_surface) == 16U);
