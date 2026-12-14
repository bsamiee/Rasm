#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <simd/vector_types.h>
#include <stdint.h>
#endif

#include "../shading/color.h"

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
} shader_girih;

typedef struct shader_studio {
    simd_float4 wall;
    simd_float4 floor;
    simd_float2 pool;
    float horizon;
    float curve;
    float radius;
    float contact;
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
} shader_ridges;

// --- [SKY]

typedef struct shader_sky_camera {
    simd_float3 direction;
    float spread;
} shader_sky_camera;

typedef struct shader_sky_air {
    simd_float3 ground;
    float altitude;
    float turbidity;
    float sun;
} shader_sky_air;

typedef struct shader_clear_sky {
    shader_sky_camera camera;
    simd_float3 sun;
    float exposure;
    rasm_metal_display_encoding encoding;
} shader_clear_sky;

typedef struct shader_clouds {
    shader_sky_camera camera;
    simd_float3 sun;
    simd_float2 base;
    simd_float2 travel;
    float coverage;
    float density;
    float turbulence;
    float sunlight;
    float altitude;
    float reach;
    float history;
    uint32_t steps;
    uint32_t seed;
} shader_clouds;

static_assert(sizeof(shader_color_point) == 24U && alignof(shader_color_point) == 8U);
static_assert(sizeof(shader_color_field) == 20U && alignof(shader_color_field) == 4U);
static_assert(sizeof(shader_girih) == 80U && alignof(shader_girih) == 16U);
static_assert(sizeof(shader_studio) == 64U && alignof(shader_studio) == 16U);
static_assert(sizeof(shader_aurora) == 80U && alignof(shader_aurora) == 16U);
static_assert(sizeof(shader_silk) == 64U && alignof(shader_silk) == 16U);
static_assert(sizeof(shader_threads) == 80U && alignof(shader_threads) == 16U);
static_assert(sizeof(shader_hex_wave) == 16U && alignof(shader_hex_wave) == 8U);
static_assert(sizeof(shader_hex_pulse) == 64U && alignof(shader_hex_pulse) == 16U);
static_assert(sizeof(shader_truchet) == 64U && alignof(shader_truchet) == 16U);
static_assert(sizeof(shader_ridges) == 64U && alignof(shader_ridges) == 16U);
static_assert(sizeof(shader_sky_camera) == 32U && alignof(shader_sky_camera) == 16U);
static_assert(sizeof(shader_sky_air) == 32U && alignof(shader_sky_air) == 16U);
static_assert(sizeof(shader_clear_sky) == 64U && alignof(shader_clear_sky) == 16U);
static_assert(sizeof(shader_clouds) == 112U && alignof(shader_clouds) == 16U);
