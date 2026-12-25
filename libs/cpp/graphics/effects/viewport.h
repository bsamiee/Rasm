#pragma once

#ifdef __METAL_VERSION__
#include <simd/matrix_types.h>

#include <metal_stdlib>
#else
#include <simd/types.h>
#include <simd/vector_types.h>
#include <stdint.h>
#endif

#include "../shading/lines.h"
#include "../shading/projections.h"
#include "coverage.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { shader_daylight_ray_limit = 64 };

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

typedef struct shader_ambient_occlusion {
    shader_view_camera camera;
    float radius;
    float thickness;
    float strength;
    float filter_distance;
    float filter_sharpness;
    uint32_t slices;
    uint32_t steps;
    uint32_t filter_stride;
    uint32_t sequence;
} shader_ambient_occlusion;

typedef struct shader_cavity_shade {
    shader_view_camera camera;
    float ridge_gain;
    float valley_gain;
    float maximum_depth;
    uint32_t stride;
} shader_cavity_shade;

typedef struct shader_eye_dome {
    shader_view_camera camera;
    float strength;
    float long_range_influence;
    uint32_t short_radius;
    uint32_t long_radius;
} shader_eye_dome;

typedef struct shader_contact_shadow {
    shader_view_camera camera;
    simd_float3 light;
    simd_float2 depth_fade;
    float length;
    float thickness;
    float normal_bias;
    float fade_from;
    uint32_t steps;
    uint32_t sequence;
} shader_contact_shadow;

typedef struct shader_occluded_ghost {
    shader_view_camera camera;
    simd_float4 tint;
    float relative_depth_bias;
    float spacing;
    float dot_radius;
    uint32_t outline_width;
} shader_occluded_ghost;

typedef struct shader_view_motion {
    simd_float4x4 current;
    simd_float4x4 previous;
} shader_view_motion;

typedef struct shader_view_history {
    float disocclusion_distance;
    float weight;
} shader_view_history;

typedef struct shader_ground_reflection {
    shader_view_camera camera;
    shader_view_plane plane;
    simd_float4 environment;
    float maximum_distance;
    float thickness;
    float reflectance;
    float plane_tolerance;
    float normal_bias;
    float roughness;
    float edge_fade;
    float normal_alignment;
    float distance_fade_start;
    uint32_t steps;
} shader_ground_reflection;

typedef struct shader_surface_print {
    simd_float4 paper;
    simd_float4 ink;
    float spacing;
    float angle;
    float wobble;
    float cross_threshold;
    float line_share;
    float cross_softness;
    float contrast;
    float maximum_radius;
    metal_surface_mark_code mark;
    metal_print_projection projection;
} shader_surface_print;

typedef struct shader_reference_grid {
    shader_view_camera camera;
    shader_view_plane plane;
    simd_float4 minor;
    simd_float4 major;
    simd_float4 horizontal;
    simd_float4 vertical;
    float unit;
    float line_width;
    float major_width_scale;
    float fade_distance;
    uint32_t subdivisions;
} shader_reference_grid;

typedef struct shader_isoline_band {
    simd_float4 ink;
    simd_float2 range;
    float origin;
    float interval;
    float line_width;
    float index_width_scale;
    float fill;
    uint32_t index_every;
    shader_texture_channel channel;
} shader_isoline_band;

typedef struct shader_material_capture {
    shader_view_camera camera;
    float rotation;
} shader_material_capture;

typedef enum shader_angle_measure : uint32_t { shader_angle_measure_slope, shader_angle_measure_aspect, shader_angle_measure_draft } shader_angle_measure;

typedef struct shader_angle_map {
    simd_float3 axis;
    simd_float3 north;
    simd_float2 range;
    float opacity;
    uint32_t bands;
    shader_angle_measure measure;
    uint32_t faceted;
} shader_angle_map;

typedef struct shader_cool_warm {
    shader_view_camera camera;
    simd_float3 light;
    simd_float3 cool;
    simd_float3 warm;
    float material_influence;
    float highlight;
    float shininess;
} shader_cool_warm;

typedef struct shader_reflection_lines {
    shader_view_camera camera;
    simd_float3 axis;
    simd_float3 dark;
    simd_float3 light;
    float softness;
    float opacity;
    uint32_t cycles;
} shader_reflection_lines;

typedef struct shader_ray_options {
    float normal_bias;
    float maximum_distance;
    uint32_t mask;
    uint32_t sequence;
} shader_ray_options;

typedef struct shader_sun_shadow {
    simd_float3 sun;
    simd_float3 up;
    shader_ray_options rays;
    float angular_radius;
} shader_sun_shadow;

typedef struct shader_sunlight {
    shader_ray_options rays;
    uint32_t count;
} shader_sunlight;

typedef struct shader_sky_exposure {
    simd_float3 up;
    shader_ray_options rays;
    float contrast;
    uint32_t count;
} shader_sky_exposure;

typedef enum shader_daylight_statistic : uint32_t { shader_daylight_statistic_total, shader_daylight_statistic_fraction } shader_daylight_statistic;

typedef struct shader_daylight_ramp {
    simd_float2 range;
    shader_daylight_statistic statistic;
} shader_daylight_ramp;

static_assert(sizeof(shader_view_camera) == 160U && alignof(shader_view_camera) == 16U);
static_assert(sizeof(shader_view_plane) == 48U && alignof(shader_view_plane) == 16U);
static_assert(sizeof(shader_draft_stroke) == 64U && alignof(shader_draft_stroke) == 16U);
static_assert(sizeof(shader_draft_lines) == 352U && alignof(shader_draft_lines) == 16U);
static_assert(sizeof(shader_section_cut) == 272U && alignof(shader_section_cut) == 16U);
static_assert(sizeof(shader_xray) == 192U && alignof(shader_xray) == 16U);
static_assert(sizeof(shader_glass_layers) == 192U && alignof(shader_glass_layers) == 16U);
static_assert(sizeof(shader_splat_view) == 224U && alignof(shader_splat_view) == 16U);
static_assert(sizeof(shader_ambient_occlusion) == 208U && alignof(shader_ambient_occlusion) == 16U);
static_assert(sizeof(shader_cavity_shade) == 176U && alignof(shader_cavity_shade) == 16U);
static_assert(sizeof(shader_eye_dome) == 176U && alignof(shader_eye_dome) == 16U);
static_assert(sizeof(shader_contact_shadow) == 208U && alignof(shader_contact_shadow) == 16U);
static_assert(sizeof(shader_occluded_ghost) == 192U && alignof(shader_occluded_ghost) == 16U);
static_assert(sizeof(shader_view_motion) == 128U && alignof(shader_view_motion) == 16U);
static_assert(sizeof(shader_view_history) == 8U && alignof(shader_view_history) == 4U);
static_assert(sizeof(shader_ground_reflection) == 272U && alignof(shader_ground_reflection) == 16U);
static_assert(sizeof(shader_surface_print) == 80U && alignof(shader_surface_print) == 16U);
static_assert(sizeof(shader_reference_grid) == 304U && alignof(shader_reference_grid) == 16U);
static_assert(sizeof(shader_isoline_band) == 64U && alignof(shader_isoline_band) == 16U);
static_assert(sizeof(shader_material_capture) == 176U && alignof(shader_material_capture) == 16U);
static_assert(sizeof(shader_angle_map) == 64U && alignof(shader_angle_map) == 16U);
static_assert(sizeof(shader_cool_warm) == 224U && alignof(shader_cool_warm) == 16U);
static_assert(sizeof(shader_reflection_lines) == 224U && alignof(shader_reflection_lines) == 16U);
static_assert(sizeof(shader_ray_options) == 16U && alignof(shader_ray_options) == 4U);
static_assert(sizeof(shader_sun_shadow) == 64U && alignof(shader_sun_shadow) == 16U);
static_assert(sizeof(shader_sunlight) == 20U && alignof(shader_sunlight) == 4U);
static_assert(sizeof(shader_daylight_ramp) == 16U && alignof(shader_daylight_ramp) == 8U);
static_assert(sizeof(shader_sky_exposure) == 48U && alignof(shader_sky_exposure) == 16U);
