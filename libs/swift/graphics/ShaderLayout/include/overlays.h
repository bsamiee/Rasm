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

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((flag_enum)) shader_radial_menu_flags : uint32_t {
    shader_radial_menu_flags_none = 0U,
    shader_radial_menu_flags_reduce_motion = 1U << 0U,
    shader_radial_menu_flags_reduce_transparency = 1U << 1U,
    shader_radial_menu_flags_has_selection = 1U << 2U,
    shader_radial_menu_flags_fill_ring = 1U << 3U,
    shader_radial_menu_flags_center_selected = 1U << 4U,
} shader_radial_menu_flags;

typedef enum __attribute__((flag_enum)) shader_zone_flags : uint32_t {
    shader_zone_flags_none = 0U,
    shader_zone_flags_hovered = 1U << 0U,
    shader_zone_flags_active = 1U << 1U,
    shader_zone_flags_spanned = 1U << 2U,
    shader_zone_flags_highlighted = 1U << 3U,
    shader_zone_flags_reduce_motion = 1U << 4U,
    shader_zone_flags_reduce_transparency = 1U << 5U,
    shader_zone_flags_continuous_corners = 1U << 6U,
} shader_zone_flags;

typedef enum shader_zone_appearance : uint32_t {
    shader_zone_appearance_system = 0U,
    shader_zone_appearance_glass = 1U,
    shader_zone_appearance_custom = 2U,
} shader_zone_appearance;

typedef enum shader_guide_kind : uint32_t {
    shader_guide_kind_drop_zone = 0U,
    shader_guide_kind_dwindle_split = 1U,
    shader_guide_kind_snap_strip = 2U,
    shader_guide_kind_resize_seam = 3U,
    shader_guide_kind_zone_divider = 4U,
} shader_guide_kind;

typedef enum __attribute__((flag_enum)) shader_border_flags : uint32_t {
    shader_border_flags_none = 0U,
    shader_border_flags_reduce_motion = 1U << 0U,
    shader_border_flags_reduce_transparency = 1U << 1U,
    shader_border_flags_tabbed_rail = 1U << 2U,
    shader_border_flags_stacked_rail = 1U << 3U,
} shader_border_flags;

typedef enum shader_border_style : uint32_t {
    shader_border_style_solid = 0U,
    shader_border_style_rotating_gradient = 1U,
    shader_border_style_aurora = 2U,
    shader_border_style_sheen = 3U,
    shader_border_style_ring = 4U,
    shader_border_style_glow = 5U,
    shader_border_style_dashed = 6U,
    shader_border_style_breathing_glow = 7U,
    shader_border_style_corner_brackets = 8U,
    shader_border_style_neon_pulse = 9U,
    shader_border_style_liquid_shimmer = 10U,
    shader_border_style_chromatic_rim = 11U,
    shader_border_style_magnetic_snap = 12U,
} shader_border_style;

typedef enum shader_border_alignment : uint32_t {
    shader_border_alignment_inside = 0U,
    shader_border_alignment_center = 1U,
    shader_border_alignment_outside = 2U,
} shader_border_alignment;

typedef enum __attribute__((flag_enum)) shader_window_proxy_flags : uint32_t {
    shader_window_proxy_flags_none = 0U,
    shader_window_proxy_flags_hovered = 1U << 0U,
    shader_window_proxy_flags_selected = 1U << 1U,
    shader_window_proxy_flags_reduce_motion = 1U << 2U,
    shader_window_proxy_flags_reduce_transparency = 1U << 3U,
    shader_window_proxy_flags_continuous_corners = 1U << 4U,
} shader_window_proxy_flags;

typedef enum shader_window_proxy_mode : uint32_t {
    shader_window_proxy_mode_card = 0U,
    shader_window_proxy_mode_genie = 1U,
    shader_window_proxy_mode_dissolve = 2U,
    shader_window_proxy_mode_burn = 3U,
    shader_window_proxy_mode_wipe = 4U,
    shader_window_proxy_mode_pixelate = 5U,
    shader_window_proxy_mode_circle = 6U,
    shader_window_proxy_mode_edge_peek = 7U,
} shader_window_proxy_mode;

typedef enum shader_edge_direction : uint32_t {
    shader_edge_direction_bottom = 0U,
    shader_edge_direction_top = 1U,
    shader_edge_direction_left = 2U,
    shader_edge_direction_right = 3U,
} shader_edge_direction;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct shader_overlay_viewport {
    simd_float2 inv_size;
    float pixel_scale;
    float inv_pixel_scale;
} shader_overlay_viewport;

typedef struct shader_radial_menu_uniforms {
    shader_overlay_viewport viewport;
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
    shader_radial_menu_flags flags;
    float ring_origin;
    uint32_t reserved[3];
} shader_radial_menu_uniforms;

typedef struct shader_zone_pass_uniforms {
    shader_overlay_viewport viewport;
    simd_float4 glow_color;
    simd_float4 shadow_color;
    float morph_k;
    float shadow_feather;
    float hdr_boost;
    float glass_rim_intensity;
    uint32_t zone_offset;
    uint32_t zone_count;
    shader_zone_appearance appearance;
    shader_zone_flags flags;
} shader_zone_pass_uniforms;

typedef struct shader_zone_instance {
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
    shader_zone_flags state_flags;
    simd_float2 shadow_offset;
} shader_zone_instance;

typedef struct shader_tiling_guide_instance {
    simd_float4 bounds;
    simd_float4 primary_color;
    simd_float4 secondary_color;
    simd_float2 pointer;
    float line_width;
    float center_ratio;
    float corner_radius;
    float progress;
    shader_guide_kind kind;
    uint32_t active_sector;
} shader_tiling_guide_instance;

typedef struct shader_focus_border_uniforms {
    shader_overlay_viewport viewport;
    float time;
    float hdr_boost;
    float rail_width;
    float sheen_width;
    shader_border_style style;
    shader_border_flags flags;
} shader_focus_border_uniforms;

typedef struct shader_focus_border_instance {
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
    shader_border_alignment alignment;
    shader_border_flags flags;
} shader_focus_border_instance;

typedef struct shader_window_proxy_uniforms {
    shader_overlay_viewport viewport;
    simd_float4 rim_color;
    simd_float4 shadow_color;
    simd_float4 burn_color;
    float shadow_feather;
    float rim_width;
    float hdr_boost;
    float burn_ember_width;
    simd_float2 shadow_offset;
    shader_window_proxy_mode mode;
    shader_window_proxy_flags flags;
} shader_window_proxy_uniforms;

typedef struct shader_window_proxy_instance {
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
    shader_edge_direction edge;
    shader_window_proxy_flags flags;
} shader_window_proxy_instance;

static_assert(sizeof(shader_radial_menu_flags) == 4U, "shader_radial_menu_flags size");

static_assert(sizeof(shader_zone_flags) == 4U, "shader_zone_flags size");

static_assert(sizeof(shader_zone_appearance) == 4U, "shader_zone_appearance size");

static_assert(sizeof(shader_guide_kind) == 4U, "shader_guide_kind size");

static_assert(sizeof(shader_border_flags) == 4U, "shader_border_flags size");

static_assert(sizeof(shader_border_style) == 4U, "shader_border_style size");

static_assert(sizeof(shader_border_alignment) == 4U, "shader_border_alignment size");

static_assert(sizeof(shader_window_proxy_flags) == 4U, "shader_window_proxy_flags size");

static_assert(sizeof(shader_window_proxy_mode) == 4U, "shader_window_proxy_mode size");

static_assert(sizeof(shader_edge_direction) == 4U, "shader_edge_direction size");

static_assert(sizeof(shader_overlay_viewport) == 16U, "shader_overlay_viewport size");
static_assert(alignof(shader_overlay_viewport) == 8U, "shader_overlay_viewport alignment");
static_assert(__builtin_offsetof(shader_overlay_viewport, inv_size) == 0U, "shader_overlay_viewport.inv_size offset");
static_assert(__builtin_offsetof(shader_overlay_viewport, pixel_scale) == 8U, "shader_overlay_viewport.pixel_scale offset");
static_assert(__builtin_offsetof(shader_overlay_viewport, inv_pixel_scale) == 12U, "shader_overlay_viewport.inv_pixel_scale offset");

static_assert(sizeof(shader_radial_menu_uniforms) == 192U, "shader_radial_menu_uniforms size");
static_assert(alignof(shader_radial_menu_uniforms) == 16U, "shader_radial_menu_uniforms alignment");
static_assert(__builtin_offsetof(shader_radial_menu_uniforms, viewport) == 0U, "shader_radial_menu_uniforms.viewport offset");
static_assert(__builtin_offsetof(shader_radial_menu_uniforms, primary_color) == 16U, "shader_radial_menu_uniforms.primary_color offset");
static_assert(__builtin_offsetof(shader_radial_menu_uniforms, secondary_color) == 32U, "shader_radial_menu_uniforms.secondary_color offset");
static_assert(__builtin_offsetof(shader_radial_menu_uniforms, border_color) == 48U, "shader_radial_menu_uniforms.border_color offset");
static_assert(__builtin_offsetof(shader_radial_menu_uniforms, glow_color) == 64U, "shader_radial_menu_uniforms.glow_color offset");
static_assert(__builtin_offsetof(shader_radial_menu_uniforms, center) == 80U, "shader_radial_menu_uniforms.center offset");
static_assert(__builtin_offsetof(shader_radial_menu_uniforms, pointer) == 88U, "shader_radial_menu_uniforms.pointer offset");
static_assert(__builtin_offsetof(shader_radial_menu_uniforms, sector_axis) == 96U, "shader_radial_menu_uniforms.sector_axis offset");
static_assert(__builtin_offsetof(shader_radial_menu_uniforms, sector_cosine) == 104U, "shader_radial_menu_uniforms.sector_cosine offset");
static_assert(__builtin_offsetof(shader_radial_menu_uniforms, commit_radius) == 108U, "shader_radial_menu_uniforms.commit_radius offset");
static_assert(__builtin_offsetof(shader_radial_menu_uniforms, time) == 112U, "shader_radial_menu_uniforms.time offset");
static_assert(__builtin_offsetof(shader_radial_menu_uniforms, progress) == 116U, "shader_radial_menu_uniforms.progress offset");
static_assert(__builtin_offsetof(shader_radial_menu_uniforms, inner_radius) == 120U, "shader_radial_menu_uniforms.inner_radius offset");
static_assert(__builtin_offsetof(shader_radial_menu_uniforms, outer_radius) == 124U, "shader_radial_menu_uniforms.outer_radius offset");
static_assert(__builtin_offsetof(shader_radial_menu_uniforms, corner_radius) == 128U, "shader_radial_menu_uniforms.corner_radius offset");
static_assert(__builtin_offsetof(shader_radial_menu_uniforms, border_width) == 132U, "shader_radial_menu_uniforms.border_width offset");
static_assert(__builtin_offsetof(shader_radial_menu_uniforms, deadzone_radius) == 136U, "shader_radial_menu_uniforms.deadzone_radius offset");
static_assert(__builtin_offsetof(shader_radial_menu_uniforms, ring_step_width) == 140U, "shader_radial_menu_uniforms.ring_step_width offset");
static_assert(__builtin_offsetof(shader_radial_menu_uniforms, rim_intensity) == 144U, "shader_radial_menu_uniforms.rim_intensity offset");
static_assert(__builtin_offsetof(shader_radial_menu_uniforms, ripple_amplitude) == 148U, "shader_radial_menu_uniforms.ripple_amplitude offset");
static_assert(__builtin_offsetof(shader_radial_menu_uniforms, hdr_boost) == 152U, "shader_radial_menu_uniforms.hdr_boost offset");
static_assert(__builtin_offsetof(shader_radial_menu_uniforms, entry_scale) == 156U, "shader_radial_menu_uniforms.entry_scale offset");
static_assert(__builtin_offsetof(shader_radial_menu_uniforms, ring_index) == 160U, "shader_radial_menu_uniforms.ring_index offset");
static_assert(__builtin_offsetof(shader_radial_menu_uniforms, max_visited_ring) == 164U, "shader_radial_menu_uniforms.max_visited_ring offset");
static_assert(__builtin_offsetof(shader_radial_menu_uniforms, segment_count) == 168U, "shader_radial_menu_uniforms.segment_count offset");
static_assert(__builtin_offsetof(shader_radial_menu_uniforms, flags) == 172U, "shader_radial_menu_uniforms.flags offset");
static_assert(__builtin_offsetof(shader_radial_menu_uniforms, ring_origin) == 176U, "shader_radial_menu_uniforms.ring_origin offset");
static_assert(__builtin_offsetof(shader_radial_menu_uniforms, reserved) == 180U, "shader_radial_menu_uniforms.reserved offset");

static_assert(sizeof(shader_zone_pass_uniforms) == 80U, "shader_zone_pass_uniforms size");
static_assert(alignof(shader_zone_pass_uniforms) == 16U, "shader_zone_pass_uniforms alignment");
static_assert(__builtin_offsetof(shader_zone_pass_uniforms, viewport) == 0U, "shader_zone_pass_uniforms.viewport offset");
static_assert(__builtin_offsetof(shader_zone_pass_uniforms, glow_color) == 16U, "shader_zone_pass_uniforms.glow_color offset");
static_assert(__builtin_offsetof(shader_zone_pass_uniforms, shadow_color) == 32U, "shader_zone_pass_uniforms.shadow_color offset");
static_assert(__builtin_offsetof(shader_zone_pass_uniforms, morph_k) == 48U, "shader_zone_pass_uniforms.morph_k offset");
static_assert(__builtin_offsetof(shader_zone_pass_uniforms, shadow_feather) == 52U, "shader_zone_pass_uniforms.shadow_feather offset");
static_assert(__builtin_offsetof(shader_zone_pass_uniforms, hdr_boost) == 56U, "shader_zone_pass_uniforms.hdr_boost offset");
static_assert(__builtin_offsetof(shader_zone_pass_uniforms, glass_rim_intensity) == 60U, "shader_zone_pass_uniforms.glass_rim_intensity offset");
static_assert(__builtin_offsetof(shader_zone_pass_uniforms, zone_offset) == 64U, "shader_zone_pass_uniforms.zone_offset offset");
static_assert(__builtin_offsetof(shader_zone_pass_uniforms, zone_count) == 68U, "shader_zone_pass_uniforms.zone_count offset");
static_assert(__builtin_offsetof(shader_zone_pass_uniforms, appearance) == 72U, "shader_zone_pass_uniforms.appearance offset");
static_assert(__builtin_offsetof(shader_zone_pass_uniforms, flags) == 76U, "shader_zone_pass_uniforms.flags offset");

static_assert(sizeof(shader_zone_instance) == 112U, "shader_zone_instance size");
static_assert(alignof(shader_zone_instance) == 16U, "shader_zone_instance alignment");
static_assert(__builtin_offsetof(shader_zone_instance, bounds) == 0U, "shader_zone_instance.bounds offset");
static_assert(__builtin_offsetof(shader_zone_instance, corner_radii) == 16U, "shader_zone_instance.corner_radii offset");
static_assert(__builtin_offsetof(shader_zone_instance, fill_color) == 32U, "shader_zone_instance.fill_color offset");
static_assert(__builtin_offsetof(shader_zone_instance, accent_color) == 48U, "shader_zone_instance.accent_color offset");
static_assert(__builtin_offsetof(shader_zone_instance, border_color) == 64U, "shader_zone_instance.border_color offset");
static_assert(__builtin_offsetof(shader_zone_instance, border_width) == 80U, "shader_zone_instance.border_width offset");
static_assert(__builtin_offsetof(shader_zone_instance, glow_radius) == 84U, "shader_zone_instance.glow_radius offset");
static_assert(__builtin_offsetof(shader_zone_instance, sensitivity_halo) == 88U, "shader_zone_instance.sensitivity_halo offset");
static_assert(__builtin_offsetof(shader_zone_instance, halo_width) == 92U, "shader_zone_instance.halo_width offset");
static_assert(__builtin_offsetof(shader_zone_instance, progress) == 96U, "shader_zone_instance.progress offset");
static_assert(__builtin_offsetof(shader_zone_instance, state_flags) == 100U, "shader_zone_instance.state_flags offset");
static_assert(__builtin_offsetof(shader_zone_instance, shadow_offset) == 104U, "shader_zone_instance.shadow_offset offset");

static_assert(sizeof(shader_tiling_guide_instance) == 80U, "shader_tiling_guide_instance size");
static_assert(alignof(shader_tiling_guide_instance) == 16U, "shader_tiling_guide_instance alignment");
static_assert(__builtin_offsetof(shader_tiling_guide_instance, bounds) == 0U, "shader_tiling_guide_instance.bounds offset");
static_assert(__builtin_offsetof(shader_tiling_guide_instance, primary_color) == 16U, "shader_tiling_guide_instance.primary_color offset");
static_assert(__builtin_offsetof(shader_tiling_guide_instance, secondary_color) == 32U, "shader_tiling_guide_instance.secondary_color offset");
static_assert(__builtin_offsetof(shader_tiling_guide_instance, pointer) == 48U, "shader_tiling_guide_instance.pointer offset");
static_assert(__builtin_offsetof(shader_tiling_guide_instance, line_width) == 56U, "shader_tiling_guide_instance.line_width offset");
static_assert(__builtin_offsetof(shader_tiling_guide_instance, center_ratio) == 60U, "shader_tiling_guide_instance.center_ratio offset");
static_assert(__builtin_offsetof(shader_tiling_guide_instance, corner_radius) == 64U, "shader_tiling_guide_instance.corner_radius offset");
static_assert(__builtin_offsetof(shader_tiling_guide_instance, progress) == 68U, "shader_tiling_guide_instance.progress offset");
static_assert(__builtin_offsetof(shader_tiling_guide_instance, kind) == 72U, "shader_tiling_guide_instance.kind offset");
static_assert(__builtin_offsetof(shader_tiling_guide_instance, active_sector) == 76U, "shader_tiling_guide_instance.active_sector offset");

static_assert(sizeof(shader_focus_border_uniforms) == 40U, "shader_focus_border_uniforms size");
static_assert(alignof(shader_focus_border_uniforms) == 8U, "shader_focus_border_uniforms alignment");
static_assert(__builtin_offsetof(shader_focus_border_uniforms, viewport) == 0U, "shader_focus_border_uniforms.viewport offset");
static_assert(__builtin_offsetof(shader_focus_border_uniforms, time) == 16U, "shader_focus_border_uniforms.time offset");
static_assert(__builtin_offsetof(shader_focus_border_uniforms, hdr_boost) == 20U, "shader_focus_border_uniforms.hdr_boost offset");
static_assert(__builtin_offsetof(shader_focus_border_uniforms, rail_width) == 24U, "shader_focus_border_uniforms.rail_width offset");
static_assert(__builtin_offsetof(shader_focus_border_uniforms, sheen_width) == 28U, "shader_focus_border_uniforms.sheen_width offset");
static_assert(__builtin_offsetof(shader_focus_border_uniforms, style) == 32U, "shader_focus_border_uniforms.style offset");
static_assert(__builtin_offsetof(shader_focus_border_uniforms, flags) == 36U, "shader_focus_border_uniforms.flags offset");

static_assert(sizeof(shader_focus_border_instance) == 112U, "shader_focus_border_instance size");
static_assert(alignof(shader_focus_border_instance) == 16U, "shader_focus_border_instance alignment");
static_assert(__builtin_offsetof(shader_focus_border_instance, bounds) == 0U, "shader_focus_border_instance.bounds offset");
static_assert(__builtin_offsetof(shader_focus_border_instance, corner_radii) == 16U, "shader_focus_border_instance.corner_radii offset");
static_assert(__builtin_offsetof(shader_focus_border_instance, primary_color) == 32U, "shader_focus_border_instance.primary_color offset");
static_assert(__builtin_offsetof(shader_focus_border_instance, secondary_color) == 48U, "shader_focus_border_instance.secondary_color offset");
static_assert(__builtin_offsetof(shader_focus_border_instance, glow_color) == 64U, "shader_focus_border_instance.glow_color offset");
static_assert(__builtin_offsetof(shader_focus_border_instance, thickness) == 80U, "shader_focus_border_instance.thickness offset");
static_assert(__builtin_offsetof(shader_focus_border_instance, glow_radius) == 84U, "shader_focus_border_instance.glow_radius offset");
static_assert(__builtin_offsetof(shader_focus_border_instance, progress) == 88U, "shader_focus_border_instance.progress offset");
static_assert(__builtin_offsetof(shader_focus_border_instance, animation_speed) == 92U, "shader_focus_border_instance.animation_speed offset");
static_assert(__builtin_offsetof(shader_focus_border_instance, rail_offset) == 96U, "shader_focus_border_instance.rail_offset offset");
static_assert(__builtin_offsetof(shader_focus_border_instance, rail_span) == 100U, "shader_focus_border_instance.rail_span offset");
static_assert(__builtin_offsetof(shader_focus_border_instance, alignment) == 104U, "shader_focus_border_instance.alignment offset");
static_assert(__builtin_offsetof(shader_focus_border_instance, flags) == 108U, "shader_focus_border_instance.flags offset");

static_assert(sizeof(shader_window_proxy_uniforms) == 96U, "shader_window_proxy_uniforms size");
static_assert(alignof(shader_window_proxy_uniforms) == 16U, "shader_window_proxy_uniforms alignment");
static_assert(__builtin_offsetof(shader_window_proxy_uniforms, viewport) == 0U, "shader_window_proxy_uniforms.viewport offset");
static_assert(__builtin_offsetof(shader_window_proxy_uniforms, rim_color) == 16U, "shader_window_proxy_uniforms.rim_color offset");
static_assert(__builtin_offsetof(shader_window_proxy_uniforms, shadow_color) == 32U, "shader_window_proxy_uniforms.shadow_color offset");
static_assert(__builtin_offsetof(shader_window_proxy_uniforms, burn_color) == 48U, "shader_window_proxy_uniforms.burn_color offset");
static_assert(__builtin_offsetof(shader_window_proxy_uniforms, shadow_feather) == 64U, "shader_window_proxy_uniforms.shadow_feather offset");
static_assert(__builtin_offsetof(shader_window_proxy_uniforms, rim_width) == 68U, "shader_window_proxy_uniforms.rim_width offset");
static_assert(__builtin_offsetof(shader_window_proxy_uniforms, hdr_boost) == 72U, "shader_window_proxy_uniforms.hdr_boost offset");
static_assert(__builtin_offsetof(shader_window_proxy_uniforms, burn_ember_width) == 76U, "shader_window_proxy_uniforms.burn_ember_width offset");
static_assert(__builtin_offsetof(shader_window_proxy_uniforms, shadow_offset) == 80U, "shader_window_proxy_uniforms.shadow_offset offset");
static_assert(__builtin_offsetof(shader_window_proxy_uniforms, mode) == 88U, "shader_window_proxy_uniforms.mode offset");
static_assert(__builtin_offsetof(shader_window_proxy_uniforms, flags) == 92U, "shader_window_proxy_uniforms.flags offset");

static_assert(sizeof(shader_window_proxy_instance) == 96U, "shader_window_proxy_instance size");
static_assert(alignof(shader_window_proxy_instance) == 16U, "shader_window_proxy_instance alignment");
static_assert(__builtin_offsetof(shader_window_proxy_instance, bounds) == 0U, "shader_window_proxy_instance.bounds offset");
static_assert(__builtin_offsetof(shader_window_proxy_instance, target_bounds) == 16U, "shader_window_proxy_instance.target_bounds offset");
static_assert(__builtin_offsetof(shader_window_proxy_instance, uv_bounds) == 32U, "shader_window_proxy_instance.uv_bounds offset");
static_assert(__builtin_offsetof(shader_window_proxy_instance, corner_radii) == 48U, "shader_window_proxy_instance.corner_radii offset");
static_assert(__builtin_offsetof(shader_window_proxy_instance, progress) == 64U, "shader_window_proxy_instance.progress offset");
static_assert(__builtin_offsetof(shader_window_proxy_instance, opacity) == 68U, "shader_window_proxy_instance.opacity offset");
static_assert(__builtin_offsetof(shader_window_proxy_instance, pixel_block_size) == 72U, "shader_window_proxy_instance.pixel_block_size offset");
static_assert(__builtin_offsetof(shader_window_proxy_instance, edge_peek_extent) == 76U, "shader_window_proxy_instance.edge_peek_extent offset");
static_assert(__builtin_offsetof(shader_window_proxy_instance, feather) == 80U, "shader_window_proxy_instance.feather offset");
static_assert(__builtin_offsetof(shader_window_proxy_instance, shadow_pad) == 84U, "shader_window_proxy_instance.shadow_pad offset");
static_assert(__builtin_offsetof(shader_window_proxy_instance, edge) == 88U, "shader_window_proxy_instance.edge offset");
static_assert(__builtin_offsetof(shader_window_proxy_instance, flags) == 92U, "shader_window_proxy_instance.flags offset");
