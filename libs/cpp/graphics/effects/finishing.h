#pragma once

#ifdef __METAL_VERSION__
#include <simd/matrix_types.h>

#include <metal_stdlib>
#else
#include <simd/types.h>
#include <simd/vector_types.h>
#include <stdint.h>
#endif

#include "../shading/fields.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { shader_ink_plate_capacity = 8, shader_ink_plate_most_rounds = 64, shader_hatch_most_layers = 16 };

// --- [TYPES] ---------------------------------------------------------------------------

// --- [PRINT]

typedef struct shader_image_hatch {
    simd_float4 ink;
    simd_float4 paper;
    float angle;
    uint32_t seed;
    uint32_t layers;
    float orientation_strength;
} shader_image_hatch;

typedef struct shader_hatch_layer {
    float angle;
    float spacing;
    float length;
    float pressure;
    float onset;
    float softness;
    float jitter;
} shader_hatch_layer;

typedef struct shader_ink_plate {
    simd_float3 color;
    simd_float2 offset;
    float angle;
    float spacing;
    metal_spot_function_code screen;
} shader_ink_plate;

typedef struct shader_spot_ink {
    simd_float3 paper;
    float grain;
    float grain_frequency;
    float ink_limit;
    float regularization;
    uint32_t seed;
    uint32_t count;
    uint32_t iterations;
} shader_spot_ink;

typedef struct shader_watercolor {
    simd_float2 edge_range;
    float edge_darkening;
    float bleed;
    float granulation;
    float bloom;
    float scale;
    float paper_repeat;
    float paper_angle;
    uint32_t seed;
} shader_watercolor;

typedef struct shader_stipple {
    simd_float4 ink;
    simd_float4 paper;
    simd_uint2 image;
    simd_uint2 grid;
    simd_float2 radius;
    uint32_t seed;
    float jitter;
    float relaxation;
    float density_power;
    float faint_dot_threshold;
} shader_stipple;

static_assert(sizeof(shader_image_hatch) == 48U && alignof(shader_image_hatch) == 16U);
static_assert(sizeof(shader_hatch_layer) == 28U && alignof(shader_hatch_layer) == 4U);
static_assert(sizeof(shader_ink_plate) == 48U && alignof(shader_ink_plate) == 16U);
static_assert(sizeof(shader_spot_ink) == 48U && alignof(shader_spot_ink) == 16U);
static_assert(sizeof(shader_watercolor) == 40U && alignof(shader_watercolor) == 8U);
static_assert(sizeof(shader_stipple) == 80U && alignof(shader_stipple) == 16U);
