#pragma once

#ifdef __METAL_VERSION__
#include <simd/matrix_types.h>

#include <metal_stdlib>
#else
#include <simd/types.h>
#include <simd/vector_types.h>
#include <stdint.h>
#endif

#include "../shading/projections.h"
#include "coverage.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { shader_ray_most_samples = 8, shader_sun_most_positions = shader_ray_most_samples };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum shader_draft_cap : uint32_t { shader_draft_cap_round, shader_draft_cap_butt, shader_draft_cap_square } shader_draft_cap;

typedef struct shader_view_camera {
    simd_float4x4 projection;
    simd_float4x4 inverse;
    simd_float3 forward;
    simd_float3 origin;
} shader_view_camera;

typedef struct shader_view_plane {
    simd_float3 origin;
    simd_float3 across;
    simd_float3 up;
} shader_view_plane;

typedef struct shader_draft_stroke {
    simd_float4 color;
    simd_float4 first;
    simd_float4 second;
    float width;
    float phase;
    shader_draft_cap cap;
} shader_draft_stroke;

typedef struct shader_draft_lines {
    shader_view_camera camera;
    simd_float4 options;
    shader_draft_stroke visible;
    shader_draft_stroke hidden;
    simd_float4 pencil;
    simd_float4 graphite;
    simd_float4 visibility;
} shader_draft_lines;

typedef struct shader_section_cut {
    shader_view_camera camera;
    shader_view_plane plane;
    simd_float4 bounds;
    simd_float4 pattern;
    simd_float4 color;
    simd_float4 ink;
} shader_section_cut;

typedef struct shader_xray {
    shader_view_camera camera;
    simd_float4 style;
    simd_float4 selection;
} shader_xray;

typedef struct shader_glass_layers {
    shader_view_camera camera;
    simd_float4 tint;
    float depth_bias;
    float tail_depth_falloff;
    float tail_opacity;
    float reserved;
} shader_glass_layers;

typedef struct shader_splat_view {
    shader_view_camera camera;
    simd_uint4 counts;
    simd_float4 lower;
    simd_float4 upper;
    simd_float4 extent;
} shader_splat_view;

typedef struct shader_view_style {
    shader_view_camera camera;
    simd_float4 style;
} shader_view_style;

typedef struct shader_occlusion {
    shader_view_camera camera;
    simd_float4 style;
    simd_float4 sampling;
} shader_occlusion;

typedef struct shader_contact_shadow {
    shader_view_camera camera;
    simd_float4 light;
    simd_float4 style;
    simd_float2 fade;
    uint32_t seed;
} shader_contact_shadow;

typedef struct shader_occluded_ghost {
    shader_view_camera camera;
    simd_float4 style;
    simd_float4 tint;
} shader_occluded_ghost;

typedef struct shader_view_history {
    float tolerance;
    float current_weight;
} shader_view_history;

typedef struct shader_ground_reflection {
    shader_view_camera camera;
    shader_view_plane plane;
    simd_float4 trace;
    simd_float4 appearance;
    simd_float4 environment;
    float normal_alignment;
    float distance_fade_start;
} shader_ground_reflection;

typedef struct shader_surface_print {
    simd_float4 style;
    simd_float4 paper;
    simd_float4 ink;
    simd_float2 cross;
    metal_print_projection projection;
    uint32_t reserved[3];
} shader_surface_print;

typedef struct shader_reference_grid {
    shader_view_camera camera;
    shader_view_plane plane;
    simd_float4 style;
    simd_float4 minor;
    simd_float4 major;
    simd_float4 horizontal;
    simd_float4 vertical;
    float major_width;
} shader_reference_grid;

typedef struct shader_isoline_band {
    simd_float4 style;
    simd_float2 range;
    float origin;
    shader_texture_channel channel;
    simd_float4 ink;
    float index_width;
} shader_isoline_band;

typedef struct shader_angle_map {
    simd_float4 axis;
    simd_float4 style;
    simd_float4 north;
} shader_angle_map;

typedef struct shader_cool_warm {
    shader_view_camera camera;
    simd_float4 light;
    simd_float4 cool;
    simd_float4 warm;
} shader_cool_warm;

typedef struct shader_reflection_lines {
    shader_view_camera camera;
    simd_float4 axis;
    simd_float4 dark;
    simd_float4 light;
} shader_reflection_lines;

typedef struct shader_sun_shadow {
    simd_float4 sun;
    simd_float4 tracing;
    simd_float4 up;
} shader_sun_shadow;

typedef struct shader_sunlight {
    simd_float4 tracing;
    uint32_t count;
} shader_sunlight;

typedef struct shader_sky_exposure {
    simd_float4 sky;
    simd_float4 tracing;
    simd_float4 sampling;
} shader_sky_exposure;

static_assert(sizeof(shader_view_camera) == 160U && alignof(shader_view_camera) == 16U);
static_assert(sizeof(shader_view_plane) == 48U && alignof(shader_view_plane) == 16U);
static_assert(sizeof(shader_draft_stroke) == 64U && alignof(shader_draft_stroke) == 16U);
static_assert(sizeof(shader_draft_lines) == 352U && alignof(shader_draft_lines) == 16U);
static_assert(sizeof(shader_section_cut) == 272U && alignof(shader_section_cut) == 16U);
static_assert(sizeof(shader_xray) == 192U && alignof(shader_xray) == 16U);
static_assert(sizeof(shader_glass_layers) == 192U && alignof(shader_glass_layers) == 16U);
static_assert(sizeof(shader_splat_view) == 224U && alignof(shader_splat_view) == 16U);
static_assert(sizeof(shader_view_style) == 176U && alignof(shader_view_style) == 16U);
static_assert(sizeof(shader_occlusion) == 192U && alignof(shader_occlusion) == 16U);
static_assert(sizeof(shader_contact_shadow) == 208U && alignof(shader_contact_shadow) == 16U);
static_assert(sizeof(shader_occluded_ghost) == 192U && alignof(shader_occluded_ghost) == 16U);
static_assert(sizeof(shader_view_history) == 8U && alignof(shader_view_history) == 4U);
static_assert(sizeof(shader_ground_reflection) == 272U && alignof(shader_ground_reflection) == 16U);
static_assert(sizeof(shader_surface_print) == 80U && alignof(shader_surface_print) == 16U);
static_assert(sizeof(shader_reference_grid) == 304U && alignof(shader_reference_grid) == 16U);
static_assert(sizeof(shader_isoline_band) == 64U && alignof(shader_isoline_band) == 16U);
static_assert(sizeof(shader_angle_map) == 48U && alignof(shader_angle_map) == 16U);
static_assert(sizeof(shader_cool_warm) == 208U && alignof(shader_cool_warm) == 16U);
static_assert(sizeof(shader_reflection_lines) == 208U && alignof(shader_reflection_lines) == 16U);
static_assert(sizeof(shader_sun_shadow) == 48U && alignof(shader_sun_shadow) == 16U);
static_assert(sizeof(shader_sunlight) == 32U && alignof(shader_sunlight) == 16U);
static_assert(sizeof(shader_sky_exposure) == 48U && alignof(shader_sky_exposure) == 16U);
