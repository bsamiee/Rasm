#pragma once

#include "graphics/effects/illumination.h"
#include "graphics/effects/material.h"
#include "graphics/effects/transitions.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { overlay_standard_glow_extent = 3, overlay_minimum_segments = 3, overlay_most_taps = 64 };

enum { overlay_proxy_mode_index, overlay_proxy_texture_index };

static inline float overlay_shadow_reach(const float feather) { return shadow_deviation(feather) * shader_shadow_deviations; }

// --- [TYPES] ---------------------------------------------------------------------------

// --- [SURFACES]

typedef enum __attribute__((flag_enum)) overlay_flags : uint32_t {
    overlay_flags_none = 0U,
    overlay_flags_reduce_motion = 1U << 0U,
    overlay_flags_reduce_transparency = 1U << 1U,
    overlay_flags_continuous_corners = 1U << 2U,
    overlay_flags_hovered = 1U << 3U,
    overlay_flags_selected = 1U << 4U,
    overlay_flags_active = 1U << 5U,
    overlay_flags_highlighted = 1U << 6U,
    overlay_flags_spanned = 1U << 7U,
    overlay_flags_tabbed_rail = 1U << 8U,
    overlay_flags_stacked_rail = 1U << 9U,
    overlay_flags_has_selection = 1U << 10U,
    overlay_flags_center_selected = 1U << 11U,
    overlay_flags_fill_ring = 1U << 12U
} overlay_flags;

typedef struct overlay_frame {
    simd_float4 shadow_color MEANING("Linear color of the shadow under a surface, clear at alpha 0");
    shader_finish_light key MEANING("Lamp the edge of a glass surface mirrors");
    simd_float2 inv_size MEANING("1 over the size of the drawing in points");
    float pixel MEANING("Points across a pixel");
    float headroom PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Light a highlighted surface gains above paper white") USUAL(0.0F, 1.0F);
    float shadow_feather MEANING("Standard deviation of the edge of a shadow in points");
    float glow_extent MEANING("Radii over which a glow ends") USUAL(1.0F, 6.0F);
    float thickness MEANING("Points of glass a surface is thick, 0 for a flat one");
    float bezel MEANING("Points over which its edge rises to that thickness, 0 to follow the corner");
    float index PARAMETER(parameter_unit_one, 1.0F, 3.0F, "Refractive index of the glass") USUAL(1.3F, 1.8F);
    overlay_flags flags;
    shader_illumination room;
} overlay_frame;

static_assert(sizeof(overlay_frame) == 176U && alignof(overlay_frame) == 16U);

// --- [BORDERS]

typedef enum overlay_border_alignment : uint32_t { overlay_border_alignment_inside = 0U, overlay_border_alignment_center = 1U, overlay_border_alignment_outside = 2U } overlay_border_alignment;

typedef struct overlay_border_look {
    packed_float4 low MEANING("Shares of the first, second and glow color and of white where the wave is low");
    packed_float4 high MEANING("The same shares at its crest");
    packed_float4 waves MEANING("Waves in a turn around the middle, along the border, in one sweep across the bounds and through the width of the stroke");
    packed_float2 heading MEANING("Unit direction of the sweep");
    float period PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Stroke widths from one wave to the next along the border, which holds a whole number of them. 0 counts by the waves");
    float drift MEANING("Turns the wave moves in one cycle");
    float offset MEANING("Turns from the start of the border to the middle of a crest");
    float rise PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a wave over which its level grows");
    float hold PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a wave that stays at the crest");
    float fall PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a wave over which its level drops");
    float trough PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Level between two waves");
    float bend MEANING("Turns noise carries a wave off its place");
    float grain PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Features of that noise along the short side") USUAL(1.0F, 8.0F);
    float split MEANING("Turns the wave of red runs behind green, and blue ahead");
    float corner PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of half a side each corner reaches, and where the level ends. 0 keeps the whole border");
    float arm PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Stroke widths a corner runs past its curve at least");
    float rest PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Opacity of the stroke where the level is 0");
    float gas PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light that comes from the depth of a round tube, 0 for flat paint");
    float gain PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Light added at the crest") USUAL(0.0F, 4.0F);
} overlay_border_look;

typedef struct overlay_focus_border_uniforms {
    overlay_frame frame;
    overlay_border_look look;
    float time;
    float phase;
    uint32_t ramp_count;
    float rail_width;
} overlay_focus_border_uniforms;

typedef struct overlay_focus_border_instance {
    simd_float4 bounds;
    simd_float4 corner_radii;
    simd_float4 primary_color;
    simd_float4 secondary_color;
    simd_float4 glow_color;
    float thickness;
    float glow_radius;
    float progress;
    float animation_speed;
    float rail_offset;
    float rail_span;
    overlay_border_alignment alignment;
    overlay_flags flags;
} overlay_focus_border_instance;

static_assert(sizeof(overlay_border_look) == 116U && alignof(overlay_border_look) == 4U);
static_assert(sizeof(overlay_focus_border_uniforms) == 320U && alignof(overlay_focus_border_uniforms) == 16U);
static_assert(sizeof(overlay_focus_border_instance) == 112U && alignof(overlay_focus_border_instance) == 16U);

// --- [RADIAL_MENUS]

typedef struct overlay_radial_menu_uniforms {
    overlay_frame frame;
    simd_float4 primary_color;
    simd_float4 secondary_color;
    simd_float4 border_color;
    simd_float4 glow_color;
    simd_float2 center;
    simd_float2 pointer;
    simd_float2 sector_axis;
    float sector_cosine;
    float commit_radius;
    float time;
    float progress;
    float inner_radius;
    float outer_radius;
    float corner_radius;
    float border_width;
    float deadzone_radius;
    float ring_origin;
    float ring_step_width;
    float rim_intensity;
    float entry_scale;
    uint32_t ring_index;
    uint32_t max_visited_ring;
    uint32_t segment_count PARAMETER(parameter_unit_one, overlay_minimum_segments, UINT32_MAX, "Segments around the menu");
    float ripple_amplitude;
    float ripple_width PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Share of a step a ripple covers to each side");
    float tick_strength PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Glow of the line between two steps");
    float step_strength PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Glow of the step in use");
    float pointer_strength PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Glow of the dot under the pointer");
    float pointer_radius;
} overlay_radial_menu_uniforms;

static_assert(sizeof(overlay_radial_menu_uniforms) == 352U && alignof(overlay_radial_menu_uniforms) == 16U);

// --- [ZONES]

typedef struct overlay_zone_pass_uniforms {
    overlay_frame frame;
    simd_float4 glow_color;
    float morph_k;
    float accent PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the accent color a zone at rest shows, 0 to show it only in active ones");
    float halo_strength PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Opacity of the line around an active zone");
    uint32_t zone_offset;
    uint32_t zone_count MEANING("Zones in the bound slice starting at zone_offset, drawn separately or merged into one field");
} overlay_zone_pass_uniforms;

typedef struct overlay_zone_instance {
    simd_float4 bounds;
    simd_float4 corner_radii;
    simd_float4 fill_color;
    simd_float4 accent_color;
    simd_float4 border_color;
    float border_width;
    float glow_radius;
    float sensitivity_halo;
    float halo_width;
    float progress;
    overlay_flags flags;
    simd_float2 shadow_offset;
} overlay_zone_instance;

static_assert(sizeof(overlay_zone_pass_uniforms) == 224U && alignof(overlay_zone_pass_uniforms) == 16U);
static_assert(sizeof(overlay_zone_instance) == 112U && alignof(overlay_zone_instance) == 16U);

// --- [GUIDES]

typedef enum overlay_guide_kind : uint32_t {
    overlay_guide_kind_drop_zone = 0U,
    overlay_guide_kind_dwindle_split = 1U,
    overlay_guide_kind_snap_strip = 2U,
    overlay_guide_kind_resize_seam = 3U,
    overlay_guide_kind_zone_divider = 4U
} overlay_guide_kind;

typedef struct overlay_tiling_guide_instance {
    simd_float4 bounds;
    simd_float4 primary_color MEANING("Lines and grips");
    simd_float4 secondary_color MEANING("Region a drop or a snap would fill");
    simd_float2 pointer;
    float line_width;
    float center_ratio;
    float corner_radius;
    float grip MEANING("Half the side of the handle on a seam in points");
    float progress;
    overlay_guide_kind kind;
    uint32_t active_sector;
} overlay_tiling_guide_instance;

static_assert(sizeof(overlay_tiling_guide_instance) == 96U && alignof(overlay_tiling_guide_instance) == 16U);

// --- [WINDOW_PROXIES]

typedef enum overlay_window_proxy_mode : uint32_t {
    overlay_window_proxy_mode_order = 0U,
    overlay_window_proxy_mode_camera = 1U,
    overlay_window_proxy_mode_genie = 2U,
    overlay_window_proxy_mode_edge_peek = 3U
} overlay_window_proxy_mode;

typedef enum overlay_edge_direction : uint32_t {
    overlay_edge_direction_bottom = 0U,
    overlay_edge_direction_top = 1U,
    overlay_edge_direction_left = 2U,
    overlay_edge_direction_right = 3U
} overlay_edge_direction;

typedef struct overlay_window_proxy_uniforms {
    overlay_frame frame;
    simd_float4 rim_color;
    simd_float4 peek_color MEANING("Linear color of the handle a peeking window leaves on the edge");
    simd_float2 shadow_offset;
    simd_float2 genie_near;
    simd_float2 genie_far;
    float genie_fade_start;
    float rim_width;
    float peek_veil PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the window that fades toward the edge");
    float peek_length MEANING("Half the length of that handle in points");
} overlay_window_proxy_uniforms;

typedef struct overlay_window_proxy_instance {
    simd_float4 bounds;
    simd_float4 target_bounds;
    simd_float4 uv_bounds;
    simd_float4 corner_radii;
    float progress;
    float opacity;
    float edge_peek_extent;
    float shadow_pad;
    overlay_edge_direction edge;
    overlay_flags flags;
    shader_order_transition order MEANING("Front that takes the window away over nothing");
    shader_camera_transition camera MEANING("First half of a cut that takes the window out of focus");
} overlay_window_proxy_instance;

static_assert(sizeof(overlay_window_proxy_uniforms) == 256U && alignof(overlay_window_proxy_uniforms) == 16U);
static_assert(sizeof(overlay_window_proxy_instance) == 96U + sizeof(shader_order_transition) + sizeof(shader_camera_transition) && alignof(overlay_window_proxy_instance) == 16U);

// --- [PRESETS] -------------------------------------------------------------------------

#define PAINTED(first, second, glow, white) {first, second, glow, white}
#define FLAT .hold = 1.0F, .rest = 1.0F
#define FIRST PAINTED(1.0F, 0.0F, 0.0F, 0.0F)
#define SECOND PAINTED(0.0F, 1.0F, 0.0F, 0.0F)

PRESET overlay_border_look overlay_border_look_solid = {.high = FIRST, FLAT};
PRESET overlay_border_look overlay_border_look_glow = {.high = PAINTED(0.65F, 0.0F, 0.35F, 0.0F), FLAT};
PRESET overlay_border_look overlay_border_look_rotating_gradient = {
    .low = FIRST, .high = SECOND, .waves = {1.0F, 0.0F, 0.0F, 0.0F}, .drift = -1.0F, .offset = 0.5F, .rise = 0.5F, .fall = 0.5F, .rest = 1.0F
};
PRESET overlay_border_look overlay_border_look_aurora = {
    .low = PAINTED(0.45F, 0.0F, 0.0F, 0.0F),
    .high = PAINTED(0.45F, 0.0F, 0.0F, 0.55F),
    .waves = {1.0F, 0.0F, 0.0F, 0.0F},
    .drift = 1.0F,
    .rise = 1.0F,
    .bend = 0.1F,
    .grain = 2.0F,
    .split = 1.0F / 3.0F,
    .rest = 1.0F
};
PRESET overlay_border_look overlay_border_look_sheen = {
    .low = FIRST, .high = SECOND, .waves = {0.0F, 0.0F, 0.5F, 0.0F}, .heading = {0.70710678F, 0.70710678F}, .drift = -1.0F, .offset = 0.5F, .rise = 0.1F, .fall = 0.1F, .rest = 1.0F
};
PRESET overlay_border_look overlay_border_look_ring = {.low = SECOND, .high = FIRST, .waves = {0.0F, 0.0F, 0.0F, 1.0F}, .rise = 0.25F, .fall = 0.25F, .rest = 1.0F};
PRESET overlay_border_look overlay_border_look_chromatic_rim = {
    .low = FIRST, .high = SECOND, .waves = {0.0F, 0.0F, 0.0F, 0.5F}, .offset = 0.375F, .rise = 0.5F, .hold = 0.25F, .split = 0.175F, .rest = 1.0F
};
PRESET overlay_border_look overlay_border_look_dashed = {.low = FIRST, .high = FIRST, .period = 6.0F, .drift = 1.0F, .hold = 0.6F};
PRESET overlay_border_look overlay_border_look_breathing_glow = {.low = FIRST, .high = PAINTED(0.35F, 0.0F, 0.65F, 0.0F), .drift = 1.0F, .rise = 0.5F, .fall = 0.5F, .rest = 0.55F};
PRESET overlay_border_look overlay_border_look_corner_brackets = {.low = FIRST, .high = FIRST, .hold = 1.0F, .corner = 0.2F, .arm = 4.0F};
PRESET overlay_border_look overlay_border_look_magnetic_snap = {.low = FIRST, .high = SECOND, .drift = 1.0F, .rise = 0.5F, .fall = 0.5F, .trough = 0.65F, .corner = 0.16F, .arm = 4.0F, .rest = 0.65F};
PRESET overlay_border_look overlay_border_look_neon_pulse = {
    .low = PAINTED(0.9F, 0.0F, 0.0F, 0.1F),
    .high = PAINTED(0.0F, 0.75F, 0.0F, 0.25F),
    .waves = {1.0F, 0.0F, 0.0F, 0.0F},
    .drift = -1.0F,
    .offset = 0.5F,
    .rise = 0.17F,
    .hold = 0.1F,
    .fall = 0.17F,
    .rest = 0.85F,
    .gas = 1.0F,
    .gain = 1.0F
};
PRESET overlay_border_look overlay_border_look_liquid_shimmer = {
    .low = FIRST, .high = SECOND, .waves = {3.0F, 0.0F, 0.0F, 0.0F}, .drift = 1.0F, .rise = 0.5F, .fall = 0.5F, .bend = 0.45F, .grain = 3.0F, .rest = 1.0F
};

#undef PAINTED
#undef FLAT
#undef FIRST
#undef SECOND
