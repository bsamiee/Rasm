#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <simd/vector_types.h>
#include <stdint.h>
#endif

#include "../shading/color.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum shader_scatter_shape : uint32_t { shader_scatter_shape_disk, shader_scatter_shape_square, shader_scatter_shape_triangle, shader_scatter_shape_diamond } shader_scatter_shape;

typedef enum shader_comparison_mode : uint32_t {
    shader_comparison_mode_split,
    shader_comparison_mode_blink,
    shader_comparison_mode_perceptual,
    shader_comparison_mode_signed_lightness
} shader_comparison_mode;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct shader_series_style {
    simd_float4 viewport;
    simd_float4 style;
    simd_float4 line;
} shader_series_style;

typedef struct shader_waveform_style {
    simd_float4 viewport;
    simd_float4 settings;
    simd_float4 played;
    simd_float4 remaining;
} shader_waveform_style;

typedef struct shader_density_style {
    simd_float4 grid;
    simd_float4 view;
    simd_float4 style;
} shader_density_style;

typedef struct shader_scatter_mark {
    simd_float2 location;
    float radius;
    shader_scatter_shape shape;
    uint32_t category;
    float opacity;
    float corner;
    uint32_t reserved;
} shader_scatter_mark;

typedef struct shader_scatter_style {
    simd_float4 style;
    simd_float4 view;
    simd_float4 grid;
    simd_float4 outline;
} shader_scatter_style;

typedef struct shader_image_comparison {
    simd_float4 transform;
    simd_float4 style;
    simd_float4 shift;
} shader_image_comparison;

typedef struct shader_heat_cells {
    simd_float4 geometry;
    simd_float4 treatment;
    simd_float4 missing;
    simd_float4 hatch;
} shader_heat_cells;

typedef struct shader_line_convolution {
    simd_float4 config;
    simd_float4 range;
} shader_line_convolution;

typedef struct shader_glyph_style {
    simd_float4 crop;
    simd_float4 geometry;
    simd_float4 optics;
    simd_float4 light;
    simd_float4 face;
    simd_float4 outline;
    simd_float4 glow;
    simd_float4 shadow;
} shader_glyph_style;

typedef struct shader_dry_media {
    simd_float4 grain;
    simd_float4 paper;
    simd_float4 color;
} shader_dry_media;

typedef struct shader_flow_emission {
    simd_float2 extent;
    simd_float2 lifetime;
    uint32_t seed;
    metal_display_encoding encoding;
} shader_flow_emission;

typedef struct shader_flow_particle {
    simd_float2 position;
    float age;
    float lifetime;
    float radius;
    float gain;
    uint32_t generation;
    uint32_t reserved;
} shader_flow_particle;

static_assert(sizeof(shader_comparison_mode) == 4U && alignof(shader_comparison_mode) == 4U);
static_assert(sizeof(shader_series_style) == 48U && alignof(shader_series_style) == 16U);
static_assert(sizeof(shader_waveform_style) == 64U && alignof(shader_waveform_style) == 16U);
static_assert(sizeof(shader_density_style) == 48U && alignof(shader_density_style) == 16U);
static_assert(sizeof(shader_scatter_mark) == 32U && alignof(shader_scatter_mark) == 8U);
static_assert(sizeof(shader_scatter_style) == 64U && alignof(shader_scatter_style) == 16U);
static_assert(sizeof(shader_image_comparison) == 48U && alignof(shader_image_comparison) == 16U);
static_assert(sizeof(shader_heat_cells) == 64U && alignof(shader_heat_cells) == 16U);
static_assert(sizeof(shader_line_convolution) == 32U && alignof(shader_line_convolution) == 16U);
static_assert(sizeof(shader_glyph_style) == 128U && alignof(shader_glyph_style) == 16U);
static_assert(sizeof(shader_dry_media) == 48U && alignof(shader_dry_media) == 16U);
static_assert(sizeof(shader_flow_emission) == 24U && alignof(shader_flow_emission) == 8U);
static_assert(sizeof(shader_flow_particle) == 32U && alignof(shader_flow_particle) == 8U);
static_assert(sizeof(shader_scatter_shape) == 4U && alignof(shader_scatter_shape) == 4U);
