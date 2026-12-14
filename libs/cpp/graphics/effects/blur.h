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

typedef enum shader_blur_edge : uint32_t {
    shader_blur_edge_transparent = 0U,
    shader_blur_edge_clamp = 1U,
    shader_blur_edge_normalize = 2U,
} shader_blur_edge;

typedef enum shader_smear : uint32_t {
    shader_smear_straight = 0U,
    shader_smear_zoom = 1U,
    shader_smear_spin = 2U,
} shader_smear;

typedef enum shader_texture_channel : uint32_t {
    shader_texture_channel_red = 0U,
    shader_texture_channel_green = 1U,
    shader_texture_channel_blue = 2U,
    shader_texture_channel_alpha = 3U,
} shader_texture_channel;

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

typedef struct shader_mask_blur {
    simd_float2 center;
    simd_float2 half_extent;
    float radius;
    float taps;
    float corner;
    float feather;
    uint32_t inverted;
} shader_mask_blur;

typedef struct shader_field_blur {
    shader_coverage coverage;
    float radius;
    float taps;
    shader_blur_edge edge;
} shader_field_blur;

typedef struct shader_backdrop_blur {
    float radius;
    float saturation;
    float taps;
} shader_backdrop_blur;

typedef struct shader_directional_blur {
    simd_float2 center;
    float radius;
    float angle;
    float taps;
    shader_smear smear;
} shader_directional_blur;

typedef struct shader_spectral_blur {
    simd_float2 axis;
} shader_spectral_blur;

// --- [OPTICS]

typedef struct shader_bokeh_blur {
    rasm_metal_iris_parameters iris;
    float radius;
    float fringe;
    float highlights;
    float taps;
} shader_bokeh_blur;

typedef struct shader_motion_blur {
    simd_float2 velocity;
    float shutter;
} shader_motion_blur;

typedef struct shader_kuwahara {
    float radius;
    float sharpness;
} shader_kuwahara;

typedef struct shader_sharpen {
    float gain;
    float radius;
} shader_sharpen;

typedef struct shader_denoise {
    float sigma;
    float step;
} shader_denoise;

typedef struct shader_diffraction {
    float radius;
    float blades;
    float threshold;
    float intensity;
    float rotation;
} shader_diffraction;

typedef struct shader_chromatic_fringe {
    simd_float2 axis;
    float separation;
    uint32_t radial;
} shader_chromatic_fringe;

// --- [SURFACES]

typedef struct shader_blur_stage {
    float radius;
    uint32_t karis;
} shader_blur_stage;

typedef struct shader_blur_import {
    simd_uint2 origin;
    rasm_metal_display_encoding encoding;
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
    rasm_metal_display_encoding source_encoding;
    rasm_metal_display_encoding destination_encoding;
} shader_surface_blur;

static_assert(sizeof(shader_blur_edge) == 4U);
static_assert(sizeof(shader_smear) == 4U);
static_assert(sizeof(shader_texture_channel) == 4U);
static_assert(sizeof(shader_gaussian_blur) == 24U && alignof(shader_gaussian_blur) == 8U);
static_assert(sizeof(shader_kawase_blur) == 16U && alignof(shader_kawase_blur) == 4U);
static_assert(sizeof(shader_mask_blur) == 40U && alignof(shader_mask_blur) == 8U);
static_assert(sizeof(shader_field_blur) == 48U && alignof(shader_field_blur) == 16U);
static_assert(sizeof(shader_backdrop_blur) == 12U && alignof(shader_backdrop_blur) == 4U);
static_assert(sizeof(shader_directional_blur) == 24U && alignof(shader_directional_blur) == 8U);
static_assert(sizeof(shader_spectral_blur) == 8U && alignof(shader_spectral_blur) == 8U);
static_assert(sizeof(shader_bokeh_blur) == 40U && alignof(shader_bokeh_blur) == 4U);
static_assert(sizeof(shader_motion_blur) == 16U && alignof(shader_motion_blur) == 8U);
static_assert(sizeof(shader_kuwahara) == 8U && alignof(shader_kuwahara) == 4U);
static_assert(sizeof(shader_sharpen) == 8U && alignof(shader_sharpen) == 4U);
static_assert(sizeof(shader_denoise) == 8U && alignof(shader_denoise) == 4U);
static_assert(sizeof(shader_diffraction) == 20U && alignof(shader_diffraction) == 4U);
static_assert(sizeof(shader_chromatic_fringe) == 16U && alignof(shader_chromatic_fringe) == 8U);
static_assert(sizeof(shader_blur_stage) == 8U && alignof(shader_blur_stage) == 4U);
static_assert(sizeof(shader_blur_import) == 16U && alignof(shader_blur_import) == 8U);
static_assert(sizeof(shader_blur_raster) == 32U && alignof(shader_blur_raster) == 16U);
static_assert(sizeof(shader_surface_blur) == 128U && alignof(shader_surface_blur) == 16U);
