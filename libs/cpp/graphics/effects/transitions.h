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
#include "material.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct shader_transition_frame {
    float progress;
    metal_pixel_encoding source;
    metal_pixel_encoding destination;
    metal_pixel_encoding output;
} shader_transition_frame;

typedef enum shader_transition_second : uint32_t { shader_transition_second_cleared, shader_transition_second_image, shader_transition_second_layer } shader_transition_second;

typedef struct shader_transition_layer {
    float progress;
    shader_transition_second second;
    uint32_t columns;
    uint32_t rows;
} shader_transition_layer;

typedef enum shader_transition_map_kind : uint32_t {
    shader_transition_map_kind_direction,
    shader_transition_map_kind_radial,
    shader_transition_map_kind_clock,
    shader_transition_map_kind_blinds,
    shader_transition_map_kind_grid,
    shader_transition_map_kind_noise,
    shader_transition_map_kind_sampled,
    shader_transition_map_kind_coverage
} shader_transition_map_kind;

typedef struct shader_transition_map {
    shader_coverage coverage;
    simd_float2 origin;
    float angle;
    float frequency;
    shader_transition_map_kind kind;
    uint32_t seed;
    float influence;
} shader_transition_map;

static_assert(sizeof(shader_transition_frame) == 28U && alignof(shader_transition_frame) == 4U);
static_assert(sizeof(shader_transition_layer) == 16U && alignof(shader_transition_layer) == 4U);
static_assert(sizeof(shader_transition_map) == 80U && alignof(shader_transition_map) == 16U);

// --- [MOTION]

typedef struct shader_linear_crossfade {
    float highlight_weight;
} shader_linear_crossfade;

typedef enum shader_transition_displacement : uint32_t {
    shader_transition_displacement_noise,
    shader_transition_displacement_luminance,
    shader_transition_displacement_sampled
} shader_transition_displacement;

typedef struct shader_displace_crossfade {
    shader_transition_displacement displacement;
    float reach;
    float angle;
    float frequency;
    float blur_radius;
    uint32_t seed;
} shader_displace_crossfade;

typedef struct shader_transition_shutter {
    simd_float2 interval;
    float taper;
    uint32_t taps;
    uint32_t seed;
} shader_transition_shutter;

typedef struct shader_cross_zoom {
    simd_float2 center;
    float scale;
    shader_transition_shutter shutter;
} shader_cross_zoom;

typedef struct shader_whip_pan {
    float distance;
    float angle;
    shader_transition_shutter shutter;
} shader_whip_pan;

typedef struct shader_genie_warp {
    simd_float2 flow;
    float target;
    float pinch;
    float lift;
} shader_genie_warp;

typedef struct shader_swirl {
    simd_float2 center;
    float radius;
    float angle;
    float falloff;
} shader_swirl;

typedef struct shader_pixelate {
    float block;
} shader_pixelate;

typedef struct shader_bokeh_dissolve {
    metal_iris_parameters iris;
    float radius;
    float level;
    float highlight_gain;
    float phase;
    uint32_t taps;
} shader_bokeh_dissolve;

typedef struct shader_flow_morph {
    float consistency;
    float strength;
    float maximum_travel;
} shader_flow_morph;

typedef struct shader_depth_push {
    float distance;
    float angle;
    uint32_t steps;
} shader_depth_push;

static_assert(sizeof(shader_linear_crossfade) == 4U && alignof(shader_linear_crossfade) == 4U);
static_assert(sizeof(shader_displace_crossfade) == 24U && alignof(shader_displace_crossfade) == 4U);
static_assert(sizeof(shader_transition_shutter) == 24U && alignof(shader_transition_shutter) == 8U);
static_assert(sizeof(shader_cross_zoom) == 40U && alignof(shader_cross_zoom) == 8U);
static_assert(sizeof(shader_whip_pan) == 32U && alignof(shader_whip_pan) == 8U);
static_assert(sizeof(shader_genie_warp) == 24U && alignof(shader_genie_warp) == 8U);
static_assert(sizeof(shader_swirl) == 24U && alignof(shader_swirl) == 8U);
static_assert(sizeof(shader_pixelate) == 4U && alignof(shader_pixelate) == 4U);
static_assert(sizeof(shader_bokeh_dissolve) == 44U && alignof(shader_bokeh_dissolve) == 4U);
static_assert(sizeof(shader_flow_morph) == 12U && alignof(shader_flow_morph) == 4U);
static_assert(sizeof(shader_depth_push) == 12U && alignof(shader_depth_push) == 4U);

// --- [WIPES]

typedef struct shader_map_wipe {
    simd_float4 leading;
    simd_float4 trailing;
    shader_transition_map map;
    float softness;
    float edge;
    uint32_t inverted;
    float refraction;
} shader_map_wipe;

typedef struct shader_liquid_wipe {
    simd_float4 highlight;
    simd_float2 flow;
    float amplitude;
    float reach;
    float feather;
    float band;
    float frequency;
    uint32_t seed;
    float highlight_width;
} shader_liquid_wipe;

typedef struct shader_crosswarp {
    simd_float2 flow;
    float compression;
    float curvature;
    float feather;
    float pixel;
} shader_crosswarp;

typedef struct shader_radial_sweep {
    simd_float2 center;
    float start;
    float direction;
    float feather;
    float span;
} shader_radial_sweep;

typedef struct shader_wind_dissolve {
    simd_float2 flow;
    simd_float2 grain;
    float reach;
    float noise;
    float feather;
    uint32_t seed;
} shader_wind_dissolve;

typedef struct shader_geometric_grid {
    shader_transition_map order;
    float cell;
    float stagger;
    float feather;
    float power;
    uint32_t inverted;
} shader_geometric_grid;

typedef struct shader_fluid_dust {
    simd_float2 flow;
    float drift;
    float noise;
    float feather;
    float frequency;
    uint32_t seed;
} shader_fluid_dust;

static_assert(sizeof(shader_map_wipe) == 128U && alignof(shader_map_wipe) == 16U);
static_assert(sizeof(shader_liquid_wipe) == 64U && alignof(shader_liquid_wipe) == 16U);
static_assert(sizeof(shader_crosswarp) == 24U && alignof(shader_crosswarp) == 8U);
static_assert(sizeof(shader_radial_sweep) == 24U && alignof(shader_radial_sweep) == 8U);
static_assert(sizeof(shader_wind_dissolve) == 32U && alignof(shader_wind_dissolve) == 8U);
static_assert(sizeof(shader_geometric_grid) == 112U && alignof(shader_geometric_grid) == 16U);
static_assert(sizeof(shader_fluid_dust) == 32U && alignof(shader_fluid_dust) == 8U);

// --- [FOLDS]

typedef struct shader_container_morph {
    simd_float4 from_rect;
    simd_float4 to_rect;
    simd_float4 shadow;
    float from_radius;
    float to_radius;
    float overlap;
    float pixel_length;
    float shadow_feather;
} shader_container_morph;

typedef struct shader_transition_material {
    shader_finish_light light;
    float ambient;
    float roughness;
    float occlusion;
} shader_transition_material;

typedef struct shader_page_curl {
    simd_float4 back;
    simd_float2 corner;
    float radius;
    float shadow;
    shader_transition_material material;
} shader_page_curl;

typedef struct shader_tile_flip {
    simd_float4 ground;
    shader_transition_map map;
    simd_float2 count;
    float angle;
    float perspective;
    float delay;
    shader_transition_material material;
} shader_tile_flip;

typedef struct shader_panel_fold {
    float folds;
    float angle;
    float depth;
    shader_transition_material material;
} shader_panel_fold;

static_assert(sizeof(shader_container_morph) == 80U && alignof(shader_container_morph) == 16U);
static_assert(sizeof(shader_transition_material) == 48U && alignof(shader_transition_material) == 16U);
static_assert(sizeof(shader_page_curl) == 80U && alignof(shader_page_curl) == 16U);
static_assert(sizeof(shader_tile_flip) == 176U && alignof(shader_tile_flip) == 16U);
static_assert(sizeof(shader_panel_fold) == 64U && alignof(shader_panel_fold) == 16U);

// --- [SHARDS]

typedef struct shader_shard_break {
    simd_float4 edge;
    simd_float2 extent;
    simd_float2 fade;
    float spin;
    float gravity;
    float spread;
    float tilt;
    float rim_width;
    float glint;
    float reveal;
    float ambient;
    shader_transition_frame frame;
} shader_shard_break;

typedef struct shader_transition_shard {
    simd_float2 pivot;
    simd_float2 point;
    simd_float2 edge;
    simd_float2 velocity;
    float spin;
    float delay;
    simd_float2 opening;
} shader_transition_shard;

static_assert(sizeof(shader_shard_break) == 96U && alignof(shader_shard_break) == 16U);
static_assert(sizeof(shader_transition_shard) == 48U && alignof(shader_transition_shard) == 8U);
