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

// --- [CONSTANTS] -----------------------------------------------------------------------

enum { shader_ink_plate_capacity = 4 };

// --- [MODELS] --------------------------------------------------------------------------

// --- [INLINE]

typedef struct shader_gain_map {
    simd_float3 minimum;
    simd_float3 maximum;
    simd_float3 gamma;
    simd_float3 standard_offset;
    simd_float3 alternate_offset;
    float weight;
} shader_gain_map;

typedef struct shader_deband {
    float radius;
    float threshold;
    float dither;
} shader_deband;

typedef struct shader_edge_antialias {
    float threshold;
    uint32_t search;
} shader_edge_antialias;

typedef struct shader_engraving {
    simd_float2 angles;
    float spacing;
    float bend;
} shader_engraving;

// --- [DEPTH]

typedef struct shader_depth_range {
    float discontinuity;
    float clear;
    float direction;
} shader_depth_range;

typedef struct shader_relight {
    shader_depth_range depth;
    float shadow_bias;
    float roughness;
    float prior_illumination;
    uint32_t lights;
} shader_relight;

typedef struct shader_relight_source {
    simd_float4 location;
    simd_float3 radiance;
    float angular_radius;
    float shadow_distance;
    float rim;
} shader_relight_source;

typedef struct shader_camera_blur {
    simd_float4x4 previous;
    shader_depth_range depth;
    float shutter;
    float reach;
    uint32_t taps;
    uint32_t tile;
} shader_camera_blur;

// --- [FILTERS]

typedef struct shader_guided_filter {
    uint32_t reach;
    uint32_t channels;
    float tolerance;
} shader_guided_filter;

typedef struct shader_dehaze {
    simd_float3 air;
    float strength;
    float minimum_transmission;
} shader_dehaze;

typedef struct shader_detail_tone {
    float edge;
    float shadows;
    float highlights;
    uint32_t levels;
} shader_detail_tone;

// --- [PRINT]

typedef struct shader_ink_contours {
    simd_float4 ink;
    simd_float4 paper;
    float width;
    float threshold;
    float softness;
    float coherence;
} shader_ink_contours;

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

// --- [DISTRIBUTION]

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

typedef struct shader_color_match {
    simd_uint2 samples;
    uint32_t bins;
    uint32_t round;
    uint32_t seed;
    float adaptation;
} shader_color_match;

static_assert(sizeof(shader_gain_map) == 96U && alignof(shader_gain_map) == 16U);
static_assert(sizeof(shader_deband) == 12U && alignof(shader_deband) == 4U);
static_assert(sizeof(shader_edge_antialias) == 8U && alignof(shader_edge_antialias) == 4U);
static_assert(sizeof(shader_engraving) == 16U && alignof(shader_engraving) == 8U);
static_assert(sizeof(shader_depth_range) == 12U && alignof(shader_depth_range) == 4U);
static_assert(sizeof(shader_relight) == 28U && alignof(shader_relight) == 4U);
static_assert(sizeof(shader_relight_source) == 48U && alignof(shader_relight_source) == 16U);
static_assert(sizeof(shader_camera_blur) == 96U && alignof(shader_camera_blur) == 16U);
static_assert(sizeof(shader_guided_filter) == 12U && alignof(shader_guided_filter) == 4U);
static_assert(sizeof(shader_dehaze) == 32U && alignof(shader_dehaze) == 16U);
static_assert(sizeof(shader_detail_tone) == 16U && alignof(shader_detail_tone) == 4U);
static_assert(sizeof(shader_ink_contours) == 48U && alignof(shader_ink_contours) == 16U);
static_assert(sizeof(shader_image_hatch) == 48U && alignof(shader_image_hatch) == 16U);
static_assert(sizeof(shader_hatch_layer) == 28U && alignof(shader_hatch_layer) == 4U);
static_assert(sizeof(shader_ink_plate) == 48U && alignof(shader_ink_plate) == 16U);
static_assert(sizeof(shader_spot_ink) == 48U && alignof(shader_spot_ink) == 16U);
static_assert(sizeof(shader_watercolor) == 40U && alignof(shader_watercolor) == 8U);
static_assert(sizeof(shader_stipple) == 80U && alignof(shader_stipple) == 16U);
static_assert(sizeof(shader_color_match) == 24U && alignof(shader_color_match) == 8U);
