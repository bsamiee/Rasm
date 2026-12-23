#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#if !defined(__cplusplus) && __STDC_VERSION__ < 202311L
#include <assert.h>
#include <stdalign.h>
#endif
#include <simd/vector_types.h>
#include <stdint.h>
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { overlay_standard_falloff_extent = 3 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct overlay_viewport {
    simd_float2 inv_size;
    float pixel_scale;
    float inv_pixel_scale;
} overlay_viewport;

typedef struct overlay_lighting {
    float direction_x;
    float direction_y;
    float ambient;
} overlay_lighting;

static_assert(sizeof(overlay_viewport) == 16U, "overlay_viewport size");
static_assert(alignof(overlay_viewport) == 8U, "overlay_viewport alignment");
static_assert(__builtin_offsetof(overlay_viewport, inv_size) == 0U, "overlay_viewport.inv_size offset");
static_assert(__builtin_offsetof(overlay_viewport, pixel_scale) == 8U, "overlay_viewport.pixel_scale offset");
static_assert(__builtin_offsetof(overlay_viewport, inv_pixel_scale) == 12U, "overlay_viewport.inv_pixel_scale offset");

static_assert(sizeof(overlay_lighting) == 12U && alignof(overlay_lighting) == 4U, "overlay_lighting layout");

// --- [RADIAL_MENUS]

typedef enum __attribute__((flag_enum)) overlay_radial_menu_flags : uint32_t {
    overlay_radial_menu_flags_none = 0U,
    overlay_radial_menu_flags_reduce_motion = 1U << 0U,
    overlay_radial_menu_flags_reduce_transparency = 1U << 1U,
    overlay_radial_menu_flags_has_selection = 1U << 2U,
    overlay_radial_menu_flags_fill_ring = 1U << 3U,
    overlay_radial_menu_flags_center_selected = 1U << 4U
} overlay_radial_menu_flags;

typedef struct overlay_radial_menu_uniforms {
    overlay_viewport viewport;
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
    float ring_step_width;
    float rim_intensity;
    float ripple_amplitude;
    float hdr_boost;
    float entry_scale;
    uint32_t ring_index;
    uint32_t max_visited_ring;
    uint32_t segment_count;
    overlay_radial_menu_flags flags;
    float ring_origin;
    overlay_lighting lighting;
} overlay_radial_menu_uniforms;

static_assert(sizeof(overlay_radial_menu_flags) == 4U, "overlay_radial_menu_flags size");

static_assert(sizeof(overlay_radial_menu_uniforms) == 192U, "overlay_radial_menu_uniforms size");
static_assert(alignof(overlay_radial_menu_uniforms) == 16U, "overlay_radial_menu_uniforms alignment");
static_assert(__builtin_offsetof(overlay_radial_menu_uniforms, viewport) == 0U, "overlay_radial_menu_uniforms.viewport offset");
static_assert(__builtin_offsetof(overlay_radial_menu_uniforms, primary_color) == 16U, "overlay_radial_menu_uniforms.primary_color offset");
static_assert(__builtin_offsetof(overlay_radial_menu_uniforms, secondary_color) == 32U, "overlay_radial_menu_uniforms.secondary_color offset");
static_assert(__builtin_offsetof(overlay_radial_menu_uniforms, border_color) == 48U, "overlay_radial_menu_uniforms.border_color offset");
static_assert(__builtin_offsetof(overlay_radial_menu_uniforms, glow_color) == 64U, "overlay_radial_menu_uniforms.glow_color offset");
static_assert(__builtin_offsetof(overlay_radial_menu_uniforms, center) == 80U, "overlay_radial_menu_uniforms.center offset");
static_assert(__builtin_offsetof(overlay_radial_menu_uniforms, pointer) == 88U, "overlay_radial_menu_uniforms.pointer offset");
static_assert(__builtin_offsetof(overlay_radial_menu_uniforms, sector_axis) == 96U, "overlay_radial_menu_uniforms.sector_axis offset");
static_assert(__builtin_offsetof(overlay_radial_menu_uniforms, sector_cosine) == 104U, "overlay_radial_menu_uniforms.sector_cosine offset");
static_assert(__builtin_offsetof(overlay_radial_menu_uniforms, commit_radius) == 108U, "overlay_radial_menu_uniforms.commit_radius offset");
static_assert(__builtin_offsetof(overlay_radial_menu_uniforms, time) == 112U, "overlay_radial_menu_uniforms.time offset");
static_assert(__builtin_offsetof(overlay_radial_menu_uniforms, progress) == 116U, "overlay_radial_menu_uniforms.progress offset");
static_assert(__builtin_offsetof(overlay_radial_menu_uniforms, inner_radius) == 120U, "overlay_radial_menu_uniforms.inner_radius offset");
static_assert(__builtin_offsetof(overlay_radial_menu_uniforms, outer_radius) == 124U, "overlay_radial_menu_uniforms.outer_radius offset");
static_assert(__builtin_offsetof(overlay_radial_menu_uniforms, corner_radius) == 128U, "overlay_radial_menu_uniforms.corner_radius offset");
static_assert(__builtin_offsetof(overlay_radial_menu_uniforms, border_width) == 132U, "overlay_radial_menu_uniforms.border_width offset");
static_assert(__builtin_offsetof(overlay_radial_menu_uniforms, deadzone_radius) == 136U, "overlay_radial_menu_uniforms.deadzone_radius offset");
static_assert(__builtin_offsetof(overlay_radial_menu_uniforms, ring_step_width) == 140U, "overlay_radial_menu_uniforms.ring_step_width offset");
static_assert(__builtin_offsetof(overlay_radial_menu_uniforms, rim_intensity) == 144U, "overlay_radial_menu_uniforms.rim_intensity offset");
static_assert(__builtin_offsetof(overlay_radial_menu_uniforms, ripple_amplitude) == 148U, "overlay_radial_menu_uniforms.ripple_amplitude offset");
static_assert(__builtin_offsetof(overlay_radial_menu_uniforms, hdr_boost) == 152U, "overlay_radial_menu_uniforms.hdr_boost offset");
static_assert(__builtin_offsetof(overlay_radial_menu_uniforms, entry_scale) == 156U, "overlay_radial_menu_uniforms.entry_scale offset");
static_assert(__builtin_offsetof(overlay_radial_menu_uniforms, ring_index) == 160U, "overlay_radial_menu_uniforms.ring_index offset");
static_assert(__builtin_offsetof(overlay_radial_menu_uniforms, max_visited_ring) == 164U, "overlay_radial_menu_uniforms.max_visited_ring offset");
static_assert(__builtin_offsetof(overlay_radial_menu_uniforms, segment_count) == 168U, "overlay_radial_menu_uniforms.segment_count offset");
static_assert(__builtin_offsetof(overlay_radial_menu_uniforms, flags) == 172U, "overlay_radial_menu_uniforms.flags offset");
static_assert(__builtin_offsetof(overlay_radial_menu_uniforms, ring_origin) == 176U, "overlay_radial_menu_uniforms.ring_origin offset");
static_assert(__builtin_offsetof(overlay_radial_menu_uniforms, lighting) == 180U, "overlay_radial_menu_uniforms.lighting offset");

// --- [ZONES]

typedef enum __attribute__((flag_enum)) overlay_zone_flags : uint32_t {
    overlay_zone_flags_none = 0U,
    overlay_zone_flags_hovered = 1U << 0U,
    overlay_zone_flags_active = 1U << 1U,
    overlay_zone_flags_spanned = 1U << 2U,
    overlay_zone_flags_highlighted = 1U << 3U,
    overlay_zone_flags_reduce_motion = 1U << 4U,
    overlay_zone_flags_reduce_transparency = 1U << 5U,
    overlay_zone_flags_continuous_corners = 1U << 6U
} overlay_zone_flags;

typedef enum overlay_zone_appearance : uint32_t { overlay_zone_appearance_system = 0U, overlay_zone_appearance_glass = 1U, overlay_zone_appearance_custom = 2U } overlay_zone_appearance;

typedef struct overlay_zone_pass_uniforms {
    overlay_viewport viewport;
    simd_float4 glow_color;
    simd_float4 shadow_color;
    float morph_k;
    float shadow_feather;
    float hdr_boost;
    float glass_rim_intensity;
    uint32_t zone_offset;
    uint32_t zone_count;
    overlay_zone_appearance appearance;
    overlay_zone_flags flags;
    overlay_lighting lighting;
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
    overlay_zone_flags state_flags;
    simd_float2 shadow_offset;
} overlay_zone_instance;

static_assert(sizeof(overlay_zone_flags) == 4U, "overlay_zone_flags size");
static_assert(sizeof(overlay_zone_appearance) == 4U, "overlay_zone_appearance size");

static_assert(sizeof(overlay_zone_pass_uniforms) == 96U, "overlay_zone_pass_uniforms size");
static_assert(alignof(overlay_zone_pass_uniforms) == 16U, "overlay_zone_pass_uniforms alignment");
static_assert(__builtin_offsetof(overlay_zone_pass_uniforms, viewport) == 0U, "overlay_zone_pass_uniforms.viewport offset");
static_assert(__builtin_offsetof(overlay_zone_pass_uniforms, glow_color) == 16U, "overlay_zone_pass_uniforms.glow_color offset");
static_assert(__builtin_offsetof(overlay_zone_pass_uniforms, shadow_color) == 32U, "overlay_zone_pass_uniforms.shadow_color offset");
static_assert(__builtin_offsetof(overlay_zone_pass_uniforms, morph_k) == 48U, "overlay_zone_pass_uniforms.morph_k offset");
static_assert(__builtin_offsetof(overlay_zone_pass_uniforms, shadow_feather) == 52U, "overlay_zone_pass_uniforms.shadow_feather offset");
static_assert(__builtin_offsetof(overlay_zone_pass_uniforms, hdr_boost) == 56U, "overlay_zone_pass_uniforms.hdr_boost offset");
static_assert(__builtin_offsetof(overlay_zone_pass_uniforms, glass_rim_intensity) == 60U, "overlay_zone_pass_uniforms.glass_rim_intensity offset");
static_assert(__builtin_offsetof(overlay_zone_pass_uniforms, zone_offset) == 64U, "overlay_zone_pass_uniforms.zone_offset offset");
static_assert(__builtin_offsetof(overlay_zone_pass_uniforms, zone_count) == 68U, "overlay_zone_pass_uniforms.zone_count offset");
static_assert(__builtin_offsetof(overlay_zone_pass_uniforms, appearance) == 72U, "overlay_zone_pass_uniforms.appearance offset");
static_assert(__builtin_offsetof(overlay_zone_pass_uniforms, flags) == 76U, "overlay_zone_pass_uniforms.flags offset");
static_assert(__builtin_offsetof(overlay_zone_pass_uniforms, lighting) == 80U, "overlay_zone_pass_uniforms.lighting offset");

static_assert(sizeof(overlay_zone_instance) == 112U, "overlay_zone_instance size");
static_assert(alignof(overlay_zone_instance) == 16U, "overlay_zone_instance alignment");
static_assert(__builtin_offsetof(overlay_zone_instance, bounds) == 0U, "overlay_zone_instance.bounds offset");
static_assert(__builtin_offsetof(overlay_zone_instance, corner_radii) == 16U, "overlay_zone_instance.corner_radii offset");
static_assert(__builtin_offsetof(overlay_zone_instance, fill_color) == 32U, "overlay_zone_instance.fill_color offset");
static_assert(__builtin_offsetof(overlay_zone_instance, accent_color) == 48U, "overlay_zone_instance.accent_color offset");
static_assert(__builtin_offsetof(overlay_zone_instance, border_color) == 64U, "overlay_zone_instance.border_color offset");
static_assert(__builtin_offsetof(overlay_zone_instance, border_width) == 80U, "overlay_zone_instance.border_width offset");
static_assert(__builtin_offsetof(overlay_zone_instance, glow_radius) == 84U, "overlay_zone_instance.glow_radius offset");
static_assert(__builtin_offsetof(overlay_zone_instance, sensitivity_halo) == 88U, "overlay_zone_instance.sensitivity_halo offset");
static_assert(__builtin_offsetof(overlay_zone_instance, halo_width) == 92U, "overlay_zone_instance.halo_width offset");
static_assert(__builtin_offsetof(overlay_zone_instance, progress) == 96U, "overlay_zone_instance.progress offset");
static_assert(__builtin_offsetof(overlay_zone_instance, state_flags) == 100U, "overlay_zone_instance.state_flags offset");
static_assert(__builtin_offsetof(overlay_zone_instance, shadow_offset) == 104U, "overlay_zone_instance.shadow_offset offset");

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
    simd_float4 primary_color;
    simd_float4 secondary_color;
    simd_float2 pointer;
    float line_width;
    float center_ratio;
    float corner_radius;
    float progress;
    overlay_guide_kind kind;
    uint32_t active_sector;
} overlay_tiling_guide_instance;

static_assert(sizeof(overlay_guide_kind) == 4U, "overlay_guide_kind size");

static_assert(sizeof(overlay_tiling_guide_instance) == 80U, "overlay_tiling_guide_instance size");
static_assert(alignof(overlay_tiling_guide_instance) == 16U, "overlay_tiling_guide_instance alignment");
static_assert(__builtin_offsetof(overlay_tiling_guide_instance, bounds) == 0U, "overlay_tiling_guide_instance.bounds offset");
static_assert(__builtin_offsetof(overlay_tiling_guide_instance, primary_color) == 16U, "overlay_tiling_guide_instance.primary_color offset");
static_assert(__builtin_offsetof(overlay_tiling_guide_instance, secondary_color) == 32U, "overlay_tiling_guide_instance.secondary_color offset");
static_assert(__builtin_offsetof(overlay_tiling_guide_instance, pointer) == 48U, "overlay_tiling_guide_instance.pointer offset");
static_assert(__builtin_offsetof(overlay_tiling_guide_instance, line_width) == 56U, "overlay_tiling_guide_instance.line_width offset");
static_assert(__builtin_offsetof(overlay_tiling_guide_instance, center_ratio) == 60U, "overlay_tiling_guide_instance.center_ratio offset");
static_assert(__builtin_offsetof(overlay_tiling_guide_instance, corner_radius) == 64U, "overlay_tiling_guide_instance.corner_radius offset");
static_assert(__builtin_offsetof(overlay_tiling_guide_instance, progress) == 68U, "overlay_tiling_guide_instance.progress offset");
static_assert(__builtin_offsetof(overlay_tiling_guide_instance, kind) == 72U, "overlay_tiling_guide_instance.kind offset");
static_assert(__builtin_offsetof(overlay_tiling_guide_instance, active_sector) == 76U, "overlay_tiling_guide_instance.active_sector offset");

// --- [BORDERS]

typedef enum __attribute__((flag_enum)) overlay_border_flags : uint32_t {
    overlay_border_flags_none = 0U,
    overlay_border_flags_reduce_motion = 1U << 0U,
    overlay_border_flags_reduce_transparency = 1U << 1U,
    overlay_border_flags_tabbed_rail = 1U << 2U,
    overlay_border_flags_stacked_rail = 1U << 3U
} overlay_border_flags;

typedef enum overlay_border_style : uint32_t {
    overlay_border_style_solid = 0U,
    overlay_border_style_rotating_gradient = 1U,
    overlay_border_style_aurora = 2U,
    overlay_border_style_sheen = 3U,
    overlay_border_style_ring = 4U,
    overlay_border_style_glow = 5U,
    overlay_border_style_dashed = 6U,
    overlay_border_style_breathing_glow = 7U,
    overlay_border_style_corner_brackets = 8U,
    overlay_border_style_neon_pulse = 9U,
    overlay_border_style_liquid_shimmer = 10U,
    overlay_border_style_chromatic_rim = 11U,
    overlay_border_style_magnetic_snap = 12U
} overlay_border_style;

typedef enum overlay_border_alignment : uint32_t { overlay_border_alignment_inside = 0U, overlay_border_alignment_center = 1U, overlay_border_alignment_outside = 2U } overlay_border_alignment;

typedef struct overlay_focus_border_uniforms {
    overlay_viewport viewport;
    float time;
    float hdr_boost;
    float rail_width;
    float sheen_width;
    overlay_border_style style;
    overlay_border_flags flags;
    float phase;
    uint32_t ramp_count;
    simd_float2 dash;
    float glow_extent_multiplier;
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
    overlay_border_flags flags;
} overlay_focus_border_instance;

static_assert(sizeof(overlay_border_flags) == 4U, "overlay_border_flags size");
static_assert(sizeof(overlay_border_style) == 4U, "overlay_border_style size");
static_assert(sizeof(overlay_border_alignment) == 4U, "overlay_border_alignment size");

static_assert(sizeof(overlay_focus_border_uniforms) == 64U, "overlay_focus_border_uniforms size");
static_assert(alignof(overlay_focus_border_uniforms) == 8U, "overlay_focus_border_uniforms alignment");
static_assert(__builtin_offsetof(overlay_focus_border_uniforms, viewport) == 0U, "overlay_focus_border_uniforms.viewport offset");
static_assert(__builtin_offsetof(overlay_focus_border_uniforms, time) == 16U, "overlay_focus_border_uniforms.time offset");
static_assert(__builtin_offsetof(overlay_focus_border_uniforms, hdr_boost) == 20U, "overlay_focus_border_uniforms.hdr_boost offset");
static_assert(__builtin_offsetof(overlay_focus_border_uniforms, rail_width) == 24U, "overlay_focus_border_uniforms.rail_width offset");
static_assert(__builtin_offsetof(overlay_focus_border_uniforms, sheen_width) == 28U, "overlay_focus_border_uniforms.sheen_width offset");
static_assert(__builtin_offsetof(overlay_focus_border_uniforms, style) == 32U, "overlay_focus_border_uniforms.style offset");
static_assert(__builtin_offsetof(overlay_focus_border_uniforms, flags) == 36U, "overlay_focus_border_uniforms.flags offset");
static_assert(__builtin_offsetof(overlay_focus_border_uniforms, phase) == 40U, "overlay_focus_border_uniforms.phase offset");
static_assert(__builtin_offsetof(overlay_focus_border_uniforms, ramp_count) == 44U, "overlay_focus_border_uniforms.ramp_count offset");
static_assert(__builtin_offsetof(overlay_focus_border_uniforms, dash) == 48U, "overlay_focus_border_uniforms.dash offset");
static_assert(__builtin_offsetof(overlay_focus_border_uniforms, glow_extent_multiplier) == 56U, "overlay_focus_border_uniforms.glow_extent_multiplier offset");

static_assert(sizeof(overlay_focus_border_instance) == 112U, "overlay_focus_border_instance size");
static_assert(alignof(overlay_focus_border_instance) == 16U, "overlay_focus_border_instance alignment");
static_assert(__builtin_offsetof(overlay_focus_border_instance, bounds) == 0U, "overlay_focus_border_instance.bounds offset");
static_assert(__builtin_offsetof(overlay_focus_border_instance, corner_radii) == 16U, "overlay_focus_border_instance.corner_radii offset");
static_assert(__builtin_offsetof(overlay_focus_border_instance, primary_color) == 32U, "overlay_focus_border_instance.primary_color offset");
static_assert(__builtin_offsetof(overlay_focus_border_instance, secondary_color) == 48U, "overlay_focus_border_instance.secondary_color offset");
static_assert(__builtin_offsetof(overlay_focus_border_instance, glow_color) == 64U, "overlay_focus_border_instance.glow_color offset");
static_assert(__builtin_offsetof(overlay_focus_border_instance, thickness) == 80U, "overlay_focus_border_instance.thickness offset");
static_assert(__builtin_offsetof(overlay_focus_border_instance, glow_radius) == 84U, "overlay_focus_border_instance.glow_radius offset");
static_assert(__builtin_offsetof(overlay_focus_border_instance, progress) == 88U, "overlay_focus_border_instance.progress offset");
static_assert(__builtin_offsetof(overlay_focus_border_instance, animation_speed) == 92U, "overlay_focus_border_instance.animation_speed offset");
static_assert(__builtin_offsetof(overlay_focus_border_instance, rail_offset) == 96U, "overlay_focus_border_instance.rail_offset offset");
static_assert(__builtin_offsetof(overlay_focus_border_instance, rail_span) == 100U, "overlay_focus_border_instance.rail_span offset");
static_assert(__builtin_offsetof(overlay_focus_border_instance, alignment) == 104U, "overlay_focus_border_instance.alignment offset");
static_assert(__builtin_offsetof(overlay_focus_border_instance, flags) == 108U, "overlay_focus_border_instance.flags offset");

// --- [WINDOW_PROXIES]

typedef enum __attribute__((flag_enum)) overlay_window_proxy_flags : uint32_t {
    overlay_window_proxy_flags_none = 0U,
    overlay_window_proxy_flags_hovered = 1U << 0U,
    overlay_window_proxy_flags_selected = 1U << 1U,
    overlay_window_proxy_flags_reduce_motion = 1U << 2U,
    overlay_window_proxy_flags_reduce_transparency = 1U << 3U,
    overlay_window_proxy_flags_continuous_corners = 1U << 4U
} overlay_window_proxy_flags;

typedef enum overlay_window_proxy_mode : uint32_t {
    overlay_window_proxy_mode_card = 0U,
    overlay_window_proxy_mode_genie = 1U,
    overlay_window_proxy_mode_dissolve = 2U,
    overlay_window_proxy_mode_burn = 3U,
    overlay_window_proxy_mode_wipe = 4U,
    overlay_window_proxy_mode_pixelate = 5U,
    overlay_window_proxy_mode_circle = 6U,
    overlay_window_proxy_mode_edge_peek = 7U
} overlay_window_proxy_mode;

typedef enum overlay_edge_direction : uint32_t {
    overlay_edge_direction_bottom = 0U,
    overlay_edge_direction_top = 1U,
    overlay_edge_direction_left = 2U,
    overlay_edge_direction_right = 3U
} overlay_edge_direction;

typedef struct overlay_window_proxy_uniforms {
    overlay_viewport viewport;
    simd_float4 rim_color;
    simd_float4 shadow_color;
    simd_float4 burn_color;
    float shadow_feather;
    float rim_width;
    float hdr_boost;
    float burn_ember_width;
    simd_float2 shadow_offset;
    overlay_window_proxy_mode mode;
    overlay_window_proxy_flags flags;
    simd_float2 genie_near;
    simd_float2 genie_far;
    float genie_fade_start;
    float grain_size;
    float burn_directional_share;
    float pixel_block_growth;
} overlay_window_proxy_uniforms;

typedef struct overlay_window_proxy_instance {
    simd_float4 bounds;
    simd_float4 target_bounds;
    simd_float4 uv_bounds;
    simd_float4 corner_radii;
    float progress;
    float opacity;
    float pixel_block_size;
    float edge_peek_extent;
    float feather;
    float shadow_pad;
    overlay_edge_direction edge;
    overlay_window_proxy_flags flags;
} overlay_window_proxy_instance;

static_assert(sizeof(overlay_window_proxy_flags) == 4U, "overlay_window_proxy_flags size");
static_assert(sizeof(overlay_window_proxy_mode) == 4U, "overlay_window_proxy_mode size");
static_assert(sizeof(overlay_edge_direction) == 4U, "overlay_edge_direction size");

static_assert(sizeof(overlay_window_proxy_uniforms) == 128U, "overlay_window_proxy_uniforms size");
static_assert(alignof(overlay_window_proxy_uniforms) == 16U, "overlay_window_proxy_uniforms alignment");
static_assert(__builtin_offsetof(overlay_window_proxy_uniforms, viewport) == 0U, "overlay_window_proxy_uniforms.viewport offset");
static_assert(__builtin_offsetof(overlay_window_proxy_uniforms, rim_color) == 16U, "overlay_window_proxy_uniforms.rim_color offset");
static_assert(__builtin_offsetof(overlay_window_proxy_uniforms, shadow_color) == 32U, "overlay_window_proxy_uniforms.shadow_color offset");
static_assert(__builtin_offsetof(overlay_window_proxy_uniforms, burn_color) == 48U, "overlay_window_proxy_uniforms.burn_color offset");
static_assert(__builtin_offsetof(overlay_window_proxy_uniforms, shadow_feather) == 64U, "overlay_window_proxy_uniforms.shadow_feather offset");
static_assert(__builtin_offsetof(overlay_window_proxy_uniforms, rim_width) == 68U, "overlay_window_proxy_uniforms.rim_width offset");
static_assert(__builtin_offsetof(overlay_window_proxy_uniforms, hdr_boost) == 72U, "overlay_window_proxy_uniforms.hdr_boost offset");
static_assert(__builtin_offsetof(overlay_window_proxy_uniforms, burn_ember_width) == 76U, "overlay_window_proxy_uniforms.burn_ember_width offset");
static_assert(__builtin_offsetof(overlay_window_proxy_uniforms, shadow_offset) == 80U, "overlay_window_proxy_uniforms.shadow_offset offset");
static_assert(__builtin_offsetof(overlay_window_proxy_uniforms, mode) == 88U, "overlay_window_proxy_uniforms.mode offset");
static_assert(__builtin_offsetof(overlay_window_proxy_uniforms, flags) == 92U, "overlay_window_proxy_uniforms.flags offset");
static_assert(__builtin_offsetof(overlay_window_proxy_uniforms, genie_near) == 96U, "overlay_window_proxy_uniforms.genie_near offset");
static_assert(__builtin_offsetof(overlay_window_proxy_uniforms, genie_far) == 104U, "overlay_window_proxy_uniforms.genie_far offset");
static_assert(__builtin_offsetof(overlay_window_proxy_uniforms, genie_fade_start) == 112U, "overlay_window_proxy_uniforms.genie_fade_start offset");
static_assert(__builtin_offsetof(overlay_window_proxy_uniforms, grain_size) == 116U, "overlay_window_proxy_uniforms.grain_size offset");
static_assert(__builtin_offsetof(overlay_window_proxy_uniforms, burn_directional_share) == 120U, "overlay_window_proxy_uniforms.burn_directional_share offset");
static_assert(__builtin_offsetof(overlay_window_proxy_uniforms, pixel_block_growth) == 124U, "overlay_window_proxy_uniforms.pixel_block_growth offset");

static_assert(sizeof(overlay_window_proxy_instance) == 96U, "overlay_window_proxy_instance size");
static_assert(alignof(overlay_window_proxy_instance) == 16U, "overlay_window_proxy_instance alignment");
static_assert(__builtin_offsetof(overlay_window_proxy_instance, bounds) == 0U, "overlay_window_proxy_instance.bounds offset");
static_assert(__builtin_offsetof(overlay_window_proxy_instance, target_bounds) == 16U, "overlay_window_proxy_instance.target_bounds offset");
static_assert(__builtin_offsetof(overlay_window_proxy_instance, uv_bounds) == 32U, "overlay_window_proxy_instance.uv_bounds offset");
static_assert(__builtin_offsetof(overlay_window_proxy_instance, corner_radii) == 48U, "overlay_window_proxy_instance.corner_radii offset");
static_assert(__builtin_offsetof(overlay_window_proxy_instance, progress) == 64U, "overlay_window_proxy_instance.progress offset");
static_assert(__builtin_offsetof(overlay_window_proxy_instance, opacity) == 68U, "overlay_window_proxy_instance.opacity offset");
static_assert(__builtin_offsetof(overlay_window_proxy_instance, pixel_block_size) == 72U, "overlay_window_proxy_instance.pixel_block_size offset");
static_assert(__builtin_offsetof(overlay_window_proxy_instance, edge_peek_extent) == 76U, "overlay_window_proxy_instance.edge_peek_extent offset");
static_assert(__builtin_offsetof(overlay_window_proxy_instance, feather) == 80U, "overlay_window_proxy_instance.feather offset");
static_assert(__builtin_offsetof(overlay_window_proxy_instance, shadow_pad) == 84U, "overlay_window_proxy_instance.shadow_pad offset");
static_assert(__builtin_offsetof(overlay_window_proxy_instance, edge) == 88U, "overlay_window_proxy_instance.edge offset");
static_assert(__builtin_offsetof(overlay_window_proxy_instance, flags) == 92U, "overlay_window_proxy_instance.flags offset");
