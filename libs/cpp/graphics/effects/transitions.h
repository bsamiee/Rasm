#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <simd/vector_types.h>
#include <stdint.h>
#endif

#include "../shading/aperture.h"
#include "../shading/color.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum shader_transition_alpha : uint32_t {
    shader_transition_alpha_premultiplied,
    shader_transition_alpha_straight,
    shader_transition_alpha_opaque,
} shader_transition_alpha;

typedef enum shader_transition_map_kind : uint32_t {
    shader_transition_map_kind_direction,
    shader_transition_map_kind_radial,
    shader_transition_map_kind_clock,
    shader_transition_map_kind_blinds,
    shader_transition_map_kind_grid,
    shader_transition_map_kind_noise,
    shader_transition_map_kind_sampled,
} shader_transition_map_kind;

typedef enum shader_transition_displacement : uint32_t {
    shader_transition_displacement_noise,
    shader_transition_displacement_luminance,
    shader_transition_displacement_sampled,
} shader_transition_displacement;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct shader_transition_pixels {
    rasm_metal_display_encoding encoding;
    shader_transition_alpha alpha;
} shader_transition_pixels;

typedef struct shader_transition_frame {
    float progress;
    shader_transition_pixels source;
    shader_transition_pixels destination;
    shader_transition_pixels output;
} shader_transition_frame;

typedef struct shader_transition_map {
    simd_float2 origin;
    float angle;
    float frequency;
    shader_transition_map_kind kind;
    uint32_t seed;
} shader_transition_map;

// --- [PAIRS]

typedef struct shader_linear_crossfade {
    float highlight_weight;
} shader_linear_crossfade;

typedef struct shader_map_wipe {
    simd_float4 leading;
    simd_float4 trailing;
    shader_transition_map map;
    float softness;
    float edge;
    uint32_t inverted;
} shader_map_wipe;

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

typedef struct shader_displace_crossfade {
    shader_transition_displacement displacement;
    float reach;
    float angle;
    float frequency;
    float blur_radius;
    uint32_t seed;
} shader_displace_crossfade;

typedef struct shader_cross_zoom {
    simd_float2 center;
    float strength;
    uint32_t taps;
    uint32_t seed;
} shader_cross_zoom;

typedef struct shader_whip_pan {
    float distance;
    float angle;
    float blur;
    uint32_t taps;
    uint32_t seed;
} shader_whip_pan;

typedef struct shader_page_curl {
    simd_float4 back;
    simd_float2 corner;
    float radius;
    float shadow;
} shader_page_curl;

typedef struct shader_tile_flip {
    simd_float4 ground;
    shader_transition_map map;
    simd_float2 count;
    float angle;
    float perspective;
    float delay;
} shader_tile_flip;

typedef struct shader_panel_fold {
    float folds;
    float angle;
    float depth;
    float shade;
} shader_panel_fold;

typedef struct shader_bokeh_dissolve {
    rasm_metal_iris_parameters iris;
    float radius;
    float highlight_gain;
    uint32_t seed;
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

typedef struct shader_shard_break {
    simd_float4 edge;
    simd_float2 extent;
    float spin;
    float gravity;
    float spread;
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

// --- [SINGLES]

typedef struct shader_liquid_wipe {
    simd_float2 flow;
    float progress;
    float amplitude;
    float reach;
    float feather;
    float band;
} shader_liquid_wipe;

typedef struct shader_genie_warp {
    float progress;
    float target;
} shader_genie_warp;

typedef struct shader_crosswarp {
    float progress;
    float direction;
} shader_crosswarp;

typedef struct shader_swirl {
    float progress;
    float radius;
} shader_swirl;

typedef struct shader_pixellate {
    float progress;
    float block;
} shader_pixellate;

typedef struct shader_radial_sweep {
    float progress;
    float feather;
} shader_radial_sweep;

typedef struct shader_wind_dissolve {
    float progress;
    float direction;
} shader_wind_dissolve;

typedef struct shader_geometric_grid {
    float progress;
    float cell;
} shader_geometric_grid;

typedef struct shader_fluid_dust {
    float progress;
    float drift;
} shader_fluid_dust;

static_assert(sizeof(shader_transition_alpha) == 4U);
static_assert(sizeof(shader_transition_map_kind) == 4U);
static_assert(sizeof(shader_transition_displacement) == 4U);
static_assert(sizeof(shader_transition_frame) == 28U && alignof(shader_transition_frame) == 4U);
static_assert(sizeof(shader_transition_map) == 24U && alignof(shader_transition_map) == 8U);
static_assert(sizeof(shader_map_wipe) == 80U && alignof(shader_map_wipe) == 16U);
static_assert(sizeof(shader_container_morph) == 80U && alignof(shader_container_morph) == 16U);
static_assert(sizeof(shader_cross_zoom) == 24U && alignof(shader_cross_zoom) == 8U);
static_assert(sizeof(shader_page_curl) == 32U && alignof(shader_page_curl) == 16U);
static_assert(sizeof(shader_tile_flip) == 64U && alignof(shader_tile_flip) == 16U);
static_assert(sizeof(shader_shard_break) == 64U && alignof(shader_shard_break) == 16U);
static_assert(sizeof(shader_transition_shard) == 48U && alignof(shader_transition_shard) == 8U);
static_assert(sizeof(shader_liquid_wipe) == 32U && alignof(shader_liquid_wipe) == 8U);
