#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <simd/vector_types.h>
#include <stdint.h>
#endif

#include "../shading/aperture.h"
#include "../shading/color.h"
#include "coverage.h"

// --- [TYPES] ---------------------------------------------------------------------------

enum { shader_blur_tap_limit = 24 };

enum { shader_diffraction_tile_size = 256, shader_diffraction_samples_per_lane = 16, shader_diffraction_lines_per_group = 512 / shader_diffraction_tile_size };

typedef enum shader_blur_edge : uint32_t { shader_blur_edge_transparent = 0U, shader_blur_edge_clamp = 1U, shader_blur_edge_normalize = 2U } shader_blur_edge;

typedef enum shader_smear : uint32_t { shader_smear_straight = 0U, shader_smear_zoom = 1U, shader_smear_spin = 2U } shader_smear;

// --- [MODELS] --------------------------------------------------------------------------

// --- [BLURS]

typedef struct shader_gaussian_blur {
    simd_float2 direction;
    float radius;
    float sigma;
    float taps;
    shader_blur_edge edge;
} shader_gaussian_blur;

typedef struct shader_kawase_blur {
    float radius;
    float stages;
    uint32_t karis;
    shader_blur_edge edge;
} shader_kawase_blur;

typedef struct shader_field_blur {
    shader_varying radius;
    float taps;
    shader_blur_edge edge;
} shader_field_blur;

typedef struct shader_backdrop_blur {
    float radius;
    float saturation;
    float brightness;
    float falloff;
    float taps;
} shader_backdrop_blur;

typedef struct shader_directional_blur {
    simd_float2 center;
    float radius;
    float angle;
    float taper;
    shader_smear smear;
    float taps;
    shader_blur_edge edge;
} shader_directional_blur;

typedef struct shader_spectral_blur {
    simd_float2 axis;
    float taps;
    shader_blur_edge edge;
} shader_spectral_blur;

// --- [OPTICS]

typedef struct shader_bokeh_blur {
    shader_varying radius;
    metal_iris_parameters iris;
    float fringe;
    float highlights;
    float taps;
    float cat_eye;
    float swirl;
} shader_bokeh_blur;

typedef struct shader_motion_blur {
    simd_float2 velocity;
    float shutter;
    float taper;
    float taps;
} shader_motion_blur;

typedef struct shader_kuwahara {
    shader_varying radius;
    float sharpness;
    float eccentricity;
} shader_kuwahara;

typedef struct shader_bilateral {
    float sigma;
    float step;
} shader_bilateral;

typedef struct shader_diffraction {
    uint32_t rays;
    uint32_t taps;
    float threshold;
} shader_diffraction;

typedef struct shader_diffraction_tile {
    uint32_t first;
    uint32_t support;
    float threshold;
    float intensity;
} shader_diffraction_tile;

typedef struct shader_chromatic_fringe {
    simd_float2 axis;
    float separation;
    float order;
    float taps;
} shader_chromatic_fringe;

// --- [SURFACES]

typedef struct shader_blur_stage {
    float radius;
    uint32_t karis;
} shader_blur_stage;

typedef struct shader_blur_import {
    simd_uint2 origin;
    metal_display_encoding encoding;
} shader_blur_import;

typedef struct shader_blur_raster {
    simd_float4 extent;
    shader_coverage_kind fit;
    shader_texture_channel channel;
    float feather;
} shader_blur_raster;

typedef struct shader_surface_blur {
    shader_blur_raster radius_field;
    shader_blur_raster application_mask;
    simd_float4 tint;
    simd_float2 extent;
    simd_uint2 origin;
    uint32_t aligned;
    int32_t size;
    float pixel_length;
    float max_lod;
    shader_blur_edge edge;
    metal_display_encoding source_encoding;
    metal_display_encoding destination_encoding;
} shader_surface_blur;

static_assert(sizeof(shader_gaussian_blur) == 24U && alignof(shader_gaussian_blur) == 8U);
static_assert(sizeof(shader_kawase_blur) == 16U && alignof(shader_kawase_blur) == 4U);
static_assert(sizeof(shader_field_blur) == 80U && alignof(shader_field_blur) == 16U);
static_assert(sizeof(shader_backdrop_blur) == 20U && alignof(shader_backdrop_blur) == 4U);
static_assert(sizeof(shader_directional_blur) == 32U && alignof(shader_directional_blur) == 8U);
static_assert(sizeof(shader_spectral_blur) == 16U && alignof(shader_spectral_blur) == 8U);
static_assert(sizeof(shader_bokeh_blur) == 112U && alignof(shader_bokeh_blur) == 16U);
static_assert(sizeof(shader_motion_blur) == 24U && alignof(shader_motion_blur) == 8U);
static_assert(sizeof(shader_kuwahara) == 80U && alignof(shader_kuwahara) == 16U);
static_assert(sizeof(shader_bilateral) == 8U && alignof(shader_bilateral) == 4U);
static_assert(sizeof(shader_diffraction) == 12U && alignof(shader_diffraction) == 4U);
static_assert(sizeof(shader_chromatic_fringe) == 24U && alignof(shader_chromatic_fringe) == 8U);
static_assert(sizeof(shader_blur_stage) == 8U && alignof(shader_blur_stage) == 4U);
static_assert(sizeof(shader_blur_import) == 16U && alignof(shader_blur_import) == 8U);
static_assert(sizeof(shader_blur_raster) == 32U && alignof(shader_blur_raster) == 16U);
static_assert(sizeof(shader_surface_blur) == 128U && alignof(shader_surface_blur) == 16U);
static_assert(sizeof(shader_blur_edge) == 4U && alignof(shader_blur_edge) == 4U);
static_assert(sizeof(shader_smear) == 4U && alignof(shader_smear) == 4U);
