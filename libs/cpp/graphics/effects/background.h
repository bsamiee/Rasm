#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <simd/vector_types.h>
#include <stdint.h>
#endif

#include "../shading/noise.h"
#include "../shading/parameter.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { shader_most_tile_sides = 6, shader_most_curtains = 12, shader_most_strands = 64, shader_most_hex_waves = 64, shader_most_ridges = 16 };

// --- [TYPES] ---------------------------------------------------------------------------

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
    uint32_t curtains PARAMETER(parameter_unit_one, 1.0F, shader_most_curtains, "Sheets behind each other");
    metal_octaves_parameters octaves;
    float ripple_rate;
    float flow MEANING("Change of the folds per unit of phase");
    packed_float2 rays MEANING("Rays per fold, and how far they darken the sheet between them");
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
    packed_float2 warp MEANING("Waves of the wide and of the narrow bend over the short side");
    packed_float2 drift MEANING("Change of either bend per unit of phase");
    float contrast PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the way between shadow and light the folds cover");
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
    packed_float2 waves MEANING("Bends across the width of the first and of the last strand");
    packed_float2 drift MEANING("Change of either per unit of phase");
    float ripple MEANING("Radians of sway across the width");
    float stagger MEANING("Radians between neighboring strands");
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
    float lip PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the path its bright edge takes");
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

static_assert(sizeof(shader_color_point) == 24U && alignof(shader_color_point) == 8U);
static_assert(sizeof(shader_color_field) == 20U && alignof(shader_color_field) == 4U);
static_assert(sizeof(shader_girih) == 80U && alignof(shader_girih) == 16U);
static_assert(sizeof(shader_studio) == 80U && alignof(shader_studio) == 16U);
static_assert(sizeof(shader_aurora) == 144U && alignof(shader_aurora) == 16U);
static_assert(sizeof(shader_silk) == 128U && alignof(shader_silk) == 16U);
static_assert(sizeof(shader_threads) == 128U && alignof(shader_threads) == 16U);
static_assert(sizeof(shader_hex_wave) == 16U && alignof(shader_hex_wave) == 8U);
static_assert(sizeof(shader_hex_pulse) == 64U && alignof(shader_hex_pulse) == 16U);
static_assert(sizeof(shader_truchet) == 80U && alignof(shader_truchet) == 16U);
static_assert(sizeof(shader_ridges) == 96U && alignof(shader_ridges) == 16U);
