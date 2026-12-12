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

typedef enum __attribute__((flag_enum)) rasm_radial_menu_flags : uint32_t {
    rasm_radial_menu_flags_none = 0U,
    rasm_radial_menu_flags_reduce_motion = 1U << 0U,
    rasm_radial_menu_flags_reduce_transparency = 1U << 1U,
    rasm_radial_menu_flags_has_selection = 1U << 2U,
    rasm_radial_menu_flags_fill_ring = 1U << 3U,
    rasm_radial_menu_flags_center_selected = 1U << 4U,
} rasm_radial_menu_flags;

typedef enum __attribute__((flag_enum)) rasm_zone_flags : uint32_t {
    rasm_zone_flags_none = 0U,
    rasm_zone_flags_hovered = 1U << 0U,
    rasm_zone_flags_active = 1U << 1U,
    rasm_zone_flags_spanned = 1U << 2U,
    rasm_zone_flags_highlighted = 1U << 3U,
    rasm_zone_flags_reduce_motion = 1U << 4U,
    rasm_zone_flags_reduce_transparency = 1U << 5U,
    rasm_zone_flags_continuous_corners = 1U << 6U,
} rasm_zone_flags;

typedef enum rasm_zone_appearance : uint32_t {
    rasm_zone_appearance_system = 0U,
    rasm_zone_appearance_glass = 1U,
    rasm_zone_appearance_custom = 2U,
} rasm_zone_appearance;

typedef enum rasm_guide_kind : uint32_t {
    rasm_guide_kind_drop_zone = 0U,
    rasm_guide_kind_dwindle_split = 1U,
    rasm_guide_kind_snap_strip = 2U,
    rasm_guide_kind_resize_seam = 3U,
    rasm_guide_kind_zone_divider = 4U,
} rasm_guide_kind;

typedef enum __attribute__((flag_enum)) rasm_border_flags : uint32_t {
    rasm_border_flags_none = 0U,
    rasm_border_flags_reduce_motion = 1U << 0U,
    rasm_border_flags_reduce_transparency = 1U << 1U,
    rasm_border_flags_tabbed_rail = 1U << 2U,
    rasm_border_flags_stacked_rail = 1U << 3U,
} rasm_border_flags;

typedef enum rasm_border_style : uint32_t {
    rasm_border_style_solid = 0U,
    rasm_border_style_rotating_gradient = 1U,
    rasm_border_style_aurora = 2U,
    rasm_border_style_sheen = 3U,
    rasm_border_style_ring = 4U,
    rasm_border_style_glow = 5U,
    rasm_border_style_dashed = 6U,
    rasm_border_style_breathing_glow = 7U,
    rasm_border_style_corner_brackets = 8U,
    rasm_border_style_neon_pulse = 9U,
    rasm_border_style_liquid_shimmer = 10U,
    rasm_border_style_chromatic_rim = 11U,
    rasm_border_style_magnetic_snap = 12U,
} rasm_border_style;

typedef enum rasm_border_alignment : uint32_t {
    rasm_border_alignment_inside = 0U,
    rasm_border_alignment_center = 1U,
    rasm_border_alignment_outside = 2U,
} rasm_border_alignment;

typedef enum __attribute__((flag_enum)) rasm_window_proxy_flags : uint32_t {
    rasm_window_proxy_flags_none = 0U,
    rasm_window_proxy_flags_hovered = 1U << 0U,
    rasm_window_proxy_flags_selected = 1U << 1U,
    rasm_window_proxy_flags_reduce_motion = 1U << 2U,
    rasm_window_proxy_flags_reduce_transparency = 1U << 3U,
    rasm_window_proxy_flags_continuous_corners = 1U << 4U,
} rasm_window_proxy_flags;

typedef enum rasm_window_proxy_mode : uint32_t {
    rasm_window_proxy_mode_card = 0U,
    rasm_window_proxy_mode_genie = 1U,
    rasm_window_proxy_mode_dissolve = 2U,
    rasm_window_proxy_mode_burn = 3U,
    rasm_window_proxy_mode_wipe = 4U,
    rasm_window_proxy_mode_pixelate = 5U,
    rasm_window_proxy_mode_circle = 6U,
    rasm_window_proxy_mode_edge_peek = 7U,
} rasm_window_proxy_mode;

typedef enum rasm_edge_direction : uint32_t {
    rasm_edge_direction_bottom = 0U,
    rasm_edge_direction_top = 1U,
    rasm_edge_direction_left = 2U,
    rasm_edge_direction_right = 3U,
} rasm_edge_direction;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_overlay_viewport {
    simd_float2 inv_size;
    float pixel_scale;
    float inv_pixel_scale;
} rasm_overlay_viewport;

typedef struct rasm_radial_menu_uniforms {
    rasm_overlay_viewport viewport;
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
    rasm_radial_menu_flags flags;
    float ring_origin;
    uint32_t reserved[3];
} rasm_radial_menu_uniforms;

typedef struct rasm_zone_pass_uniforms {
    rasm_overlay_viewport viewport;
    simd_float4 glow_color;
    simd_float4 shadow_color;
    float morph_k;
    float shadow_feather;
    float hdr_boost;
    float glass_rim_intensity;
    uint32_t zone_offset;
    uint32_t zone_count;
    rasm_zone_appearance appearance;
    rasm_zone_flags flags;
} rasm_zone_pass_uniforms;

typedef struct rasm_zone_instance {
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
    rasm_zone_flags state_flags;
    simd_float2 shadow_offset;
} rasm_zone_instance;

typedef struct rasm_tiling_guide_instance {
    simd_float4 bounds;
    simd_float4 primary_color;
    simd_float4 secondary_color;
    simd_float2 pointer;
    float line_width;
    float center_ratio;
    float corner_radius;
    float progress;
    rasm_guide_kind kind;
    uint32_t active_sector;
} rasm_tiling_guide_instance;

typedef struct rasm_focus_border_uniforms {
    rasm_overlay_viewport viewport;
    float time;
    float hdr_boost;
    float rail_width;
    float sheen_width;
    rasm_border_style style;
    rasm_border_flags flags;
} rasm_focus_border_uniforms;

typedef struct rasm_focus_border_instance {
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
    rasm_border_alignment alignment;
    rasm_border_flags flags;
} rasm_focus_border_instance;

typedef struct rasm_window_proxy_uniforms {
    rasm_overlay_viewport viewport;
    simd_float4 rim_color;
    simd_float4 shadow_color;
    simd_float4 burn_color;
    float shadow_feather;
    float rim_width;
    float hdr_boost;
    float burn_ember_width;
    simd_float2 shadow_offset;
    rasm_window_proxy_mode mode;
    rasm_window_proxy_flags flags;
} rasm_window_proxy_uniforms;

typedef struct rasm_window_proxy_instance {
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
    rasm_edge_direction edge;
    rasm_window_proxy_flags flags;
} rasm_window_proxy_instance;

static_assert(sizeof(rasm_radial_menu_flags) == 4U, "sizeof(rasm_radial_menu_flags) == 4U");

static_assert(sizeof(rasm_zone_flags) == 4U, "sizeof(rasm_zone_flags) == 4U");

static_assert(sizeof(rasm_zone_appearance) == 4U, "sizeof(rasm_zone_appearance) == 4U");

static_assert(sizeof(rasm_guide_kind) == 4U, "sizeof(rasm_guide_kind) == 4U");

static_assert(sizeof(rasm_border_flags) == 4U, "sizeof(rasm_border_flags) == 4U");

static_assert(sizeof(rasm_border_style) == 4U, "sizeof(rasm_border_style) == 4U");

static_assert(sizeof(rasm_border_alignment) == 4U, "sizeof(rasm_border_alignment) == 4U");

static_assert(sizeof(rasm_window_proxy_flags) == 4U, "sizeof(rasm_window_proxy_flags) == 4U");

static_assert(sizeof(rasm_window_proxy_mode) == 4U, "sizeof(rasm_window_proxy_mode) == 4U");

static_assert(sizeof(rasm_edge_direction) == 4U, "sizeof(rasm_edge_direction) == 4U");

static_assert(sizeof(rasm_overlay_viewport) == 16U, "sizeof(rasm_overlay_viewport) == 16U");
static_assert(alignof(rasm_overlay_viewport) == 8U, "alignof(rasm_overlay_viewport) == 8U");
static_assert(__builtin_offsetof(rasm_overlay_viewport, inv_size) == 0U, "__builtin_offsetof(rasm_overlay_viewport, inv_size) == 0U");
static_assert(__builtin_offsetof(rasm_overlay_viewport, pixel_scale) == 8U, "__builtin_offsetof(rasm_overlay_viewport, pixel_scale) == 8U");
static_assert(__builtin_offsetof(rasm_overlay_viewport, inv_pixel_scale) == 12U, "__builtin_offsetof(rasm_overlay_viewport, inv_pixel_scale) == 12U");

static_assert(sizeof(rasm_radial_menu_uniforms) == 192U, "sizeof(rasm_radial_menu_uniforms) == 192U");
static_assert(alignof(rasm_radial_menu_uniforms) == 16U, "alignof(rasm_radial_menu_uniforms) == 16U");
static_assert(__builtin_offsetof(rasm_radial_menu_uniforms, viewport) == 0U, "__builtin_offsetof(rasm_radial_menu_uniforms, viewport) == 0U");
static_assert(__builtin_offsetof(rasm_radial_menu_uniforms, primary_color) == 16U, "__builtin_offsetof(rasm_radial_menu_uniforms, primary_color) == 16U");
static_assert(__builtin_offsetof(rasm_radial_menu_uniforms, secondary_color) == 32U, "__builtin_offsetof(rasm_radial_menu_uniforms, secondary_color) == 32U");
static_assert(__builtin_offsetof(rasm_radial_menu_uniforms, border_color) == 48U, "__builtin_offsetof(rasm_radial_menu_uniforms, border_color) == 48U");
static_assert(__builtin_offsetof(rasm_radial_menu_uniforms, glow_color) == 64U, "__builtin_offsetof(rasm_radial_menu_uniforms, glow_color) == 64U");
static_assert(__builtin_offsetof(rasm_radial_menu_uniforms, center) == 80U, "__builtin_offsetof(rasm_radial_menu_uniforms, center) == 80U");
static_assert(__builtin_offsetof(rasm_radial_menu_uniforms, pointer) == 88U, "__builtin_offsetof(rasm_radial_menu_uniforms, pointer) == 88U");
static_assert(__builtin_offsetof(rasm_radial_menu_uniforms, sector_axis) == 96U, "__builtin_offsetof(rasm_radial_menu_uniforms, sector_axis) == 96U");
static_assert(__builtin_offsetof(rasm_radial_menu_uniforms, sector_cosine) == 104U, "__builtin_offsetof(rasm_radial_menu_uniforms, sector_cosine) == 104U");
static_assert(__builtin_offsetof(rasm_radial_menu_uniforms, commit_radius) == 108U, "__builtin_offsetof(rasm_radial_menu_uniforms, commit_radius) == 108U");
static_assert(__builtin_offsetof(rasm_radial_menu_uniforms, time) == 112U, "__builtin_offsetof(rasm_radial_menu_uniforms, time) == 112U");
static_assert(__builtin_offsetof(rasm_radial_menu_uniforms, progress) == 116U, "__builtin_offsetof(rasm_radial_menu_uniforms, progress) == 116U");
static_assert(__builtin_offsetof(rasm_radial_menu_uniforms, inner_radius) == 120U, "__builtin_offsetof(rasm_radial_menu_uniforms, inner_radius) == 120U");
static_assert(__builtin_offsetof(rasm_radial_menu_uniforms, outer_radius) == 124U, "__builtin_offsetof(rasm_radial_menu_uniforms, outer_radius) == 124U");
static_assert(__builtin_offsetof(rasm_radial_menu_uniforms, corner_radius) == 128U, "__builtin_offsetof(rasm_radial_menu_uniforms, corner_radius) == 128U");
static_assert(__builtin_offsetof(rasm_radial_menu_uniforms, border_width) == 132U, "__builtin_offsetof(rasm_radial_menu_uniforms, border_width) == 132U");
static_assert(__builtin_offsetof(rasm_radial_menu_uniforms, deadzone_radius) == 136U, "__builtin_offsetof(rasm_radial_menu_uniforms, deadzone_radius) == 136U");
static_assert(__builtin_offsetof(rasm_radial_menu_uniforms, ring_step_width) == 140U, "__builtin_offsetof(rasm_radial_menu_uniforms, ring_step_width) == 140U");
static_assert(__builtin_offsetof(rasm_radial_menu_uniforms, rim_intensity) == 144U, "__builtin_offsetof(rasm_radial_menu_uniforms, rim_intensity) == 144U");
static_assert(__builtin_offsetof(rasm_radial_menu_uniforms, ripple_amplitude) == 148U, "__builtin_offsetof(rasm_radial_menu_uniforms, ripple_amplitude) == 148U");
static_assert(__builtin_offsetof(rasm_radial_menu_uniforms, hdr_boost) == 152U, "__builtin_offsetof(rasm_radial_menu_uniforms, hdr_boost) == 152U");
static_assert(__builtin_offsetof(rasm_radial_menu_uniforms, entry_scale) == 156U, "__builtin_offsetof(rasm_radial_menu_uniforms, entry_scale) == 156U");
static_assert(__builtin_offsetof(rasm_radial_menu_uniforms, ring_index) == 160U, "__builtin_offsetof(rasm_radial_menu_uniforms, ring_index) == 160U");
static_assert(__builtin_offsetof(rasm_radial_menu_uniforms, max_visited_ring) == 164U, "__builtin_offsetof(rasm_radial_menu_uniforms, max_visited_ring) == 164U");
static_assert(__builtin_offsetof(rasm_radial_menu_uniforms, segment_count) == 168U, "__builtin_offsetof(rasm_radial_menu_uniforms, segment_count) == 168U");
static_assert(__builtin_offsetof(rasm_radial_menu_uniforms, flags) == 172U, "__builtin_offsetof(rasm_radial_menu_uniforms, flags) == 172U");
static_assert(__builtin_offsetof(rasm_radial_menu_uniforms, ring_origin) == 176U, "__builtin_offsetof(rasm_radial_menu_uniforms, ring_origin) == 176U");
static_assert(__builtin_offsetof(rasm_radial_menu_uniforms, reserved) == 180U, "__builtin_offsetof(rasm_radial_menu_uniforms, reserved) == 180U");

static_assert(sizeof(rasm_zone_pass_uniforms) == 80U, "sizeof(rasm_zone_pass_uniforms) == 80U");
static_assert(alignof(rasm_zone_pass_uniforms) == 16U, "alignof(rasm_zone_pass_uniforms) == 16U");
static_assert(__builtin_offsetof(rasm_zone_pass_uniforms, viewport) == 0U, "__builtin_offsetof(rasm_zone_pass_uniforms, viewport) == 0U");
static_assert(__builtin_offsetof(rasm_zone_pass_uniforms, glow_color) == 16U, "__builtin_offsetof(rasm_zone_pass_uniforms, glow_color) == 16U");
static_assert(__builtin_offsetof(rasm_zone_pass_uniforms, shadow_color) == 32U, "__builtin_offsetof(rasm_zone_pass_uniforms, shadow_color) == 32U");
static_assert(__builtin_offsetof(rasm_zone_pass_uniforms, morph_k) == 48U, "__builtin_offsetof(rasm_zone_pass_uniforms, morph_k) == 48U");
static_assert(__builtin_offsetof(rasm_zone_pass_uniforms, shadow_feather) == 52U, "__builtin_offsetof(rasm_zone_pass_uniforms, shadow_feather) == 52U");
static_assert(__builtin_offsetof(rasm_zone_pass_uniforms, hdr_boost) == 56U, "__builtin_offsetof(rasm_zone_pass_uniforms, hdr_boost) == 56U");
static_assert(__builtin_offsetof(rasm_zone_pass_uniforms, glass_rim_intensity) == 60U, "__builtin_offsetof(rasm_zone_pass_uniforms, glass_rim_intensity) == 60U");
static_assert(__builtin_offsetof(rasm_zone_pass_uniforms, zone_offset) == 64U, "__builtin_offsetof(rasm_zone_pass_uniforms, zone_offset) == 64U");
static_assert(__builtin_offsetof(rasm_zone_pass_uniforms, zone_count) == 68U, "__builtin_offsetof(rasm_zone_pass_uniforms, zone_count) == 68U");
static_assert(__builtin_offsetof(rasm_zone_pass_uniforms, appearance) == 72U, "__builtin_offsetof(rasm_zone_pass_uniforms, appearance) == 72U");
static_assert(__builtin_offsetof(rasm_zone_pass_uniforms, flags) == 76U, "__builtin_offsetof(rasm_zone_pass_uniforms, flags) == 76U");

static_assert(sizeof(rasm_zone_instance) == 112U, "sizeof(rasm_zone_instance) == 112U");
static_assert(alignof(rasm_zone_instance) == 16U, "alignof(rasm_zone_instance) == 16U");
static_assert(__builtin_offsetof(rasm_zone_instance, bounds) == 0U, "__builtin_offsetof(rasm_zone_instance, bounds) == 0U");
static_assert(__builtin_offsetof(rasm_zone_instance, corner_radii) == 16U, "__builtin_offsetof(rasm_zone_instance, corner_radii) == 16U");
static_assert(__builtin_offsetof(rasm_zone_instance, fill_color) == 32U, "__builtin_offsetof(rasm_zone_instance, fill_color) == 32U");
static_assert(__builtin_offsetof(rasm_zone_instance, accent_color) == 48U, "__builtin_offsetof(rasm_zone_instance, accent_color) == 48U");
static_assert(__builtin_offsetof(rasm_zone_instance, border_color) == 64U, "__builtin_offsetof(rasm_zone_instance, border_color) == 64U");
static_assert(__builtin_offsetof(rasm_zone_instance, border_width) == 80U, "__builtin_offsetof(rasm_zone_instance, border_width) == 80U");
static_assert(__builtin_offsetof(rasm_zone_instance, glow_radius) == 84U, "__builtin_offsetof(rasm_zone_instance, glow_radius) == 84U");
static_assert(__builtin_offsetof(rasm_zone_instance, sensitivity_halo) == 88U, "__builtin_offsetof(rasm_zone_instance, sensitivity_halo) == 88U");
static_assert(__builtin_offsetof(rasm_zone_instance, halo_width) == 92U, "__builtin_offsetof(rasm_zone_instance, halo_width) == 92U");
static_assert(__builtin_offsetof(rasm_zone_instance, progress) == 96U, "__builtin_offsetof(rasm_zone_instance, progress) == 96U");
static_assert(__builtin_offsetof(rasm_zone_instance, state_flags) == 100U, "__builtin_offsetof(rasm_zone_instance, state_flags) == 100U");
static_assert(__builtin_offsetof(rasm_zone_instance, shadow_offset) == 104U, "__builtin_offsetof(rasm_zone_instance, shadow_offset) == 104U");

static_assert(sizeof(rasm_tiling_guide_instance) == 80U, "sizeof(rasm_tiling_guide_instance) == 80U");
static_assert(alignof(rasm_tiling_guide_instance) == 16U, "alignof(rasm_tiling_guide_instance) == 16U");
static_assert(__builtin_offsetof(rasm_tiling_guide_instance, bounds) == 0U, "__builtin_offsetof(rasm_tiling_guide_instance, bounds) == 0U");
static_assert(__builtin_offsetof(rasm_tiling_guide_instance, primary_color) == 16U, "__builtin_offsetof(rasm_tiling_guide_instance, primary_color) == 16U");
static_assert(__builtin_offsetof(rasm_tiling_guide_instance, secondary_color) == 32U, "__builtin_offsetof(rasm_tiling_guide_instance, secondary_color) == 32U");
static_assert(__builtin_offsetof(rasm_tiling_guide_instance, pointer) == 48U, "__builtin_offsetof(rasm_tiling_guide_instance, pointer) == 48U");
static_assert(__builtin_offsetof(rasm_tiling_guide_instance, line_width) == 56U, "__builtin_offsetof(rasm_tiling_guide_instance, line_width) == 56U");
static_assert(__builtin_offsetof(rasm_tiling_guide_instance, center_ratio) == 60U, "__builtin_offsetof(rasm_tiling_guide_instance, center_ratio) == 60U");
static_assert(__builtin_offsetof(rasm_tiling_guide_instance, corner_radius) == 64U, "__builtin_offsetof(rasm_tiling_guide_instance, corner_radius) == 64U");
static_assert(__builtin_offsetof(rasm_tiling_guide_instance, progress) == 68U, "__builtin_offsetof(rasm_tiling_guide_instance, progress) == 68U");
static_assert(__builtin_offsetof(rasm_tiling_guide_instance, kind) == 72U, "__builtin_offsetof(rasm_tiling_guide_instance, kind) == 72U");
static_assert(__builtin_offsetof(rasm_tiling_guide_instance, active_sector) == 76U, "__builtin_offsetof(rasm_tiling_guide_instance, active_sector) == 76U");

static_assert(sizeof(rasm_focus_border_uniforms) == 40U, "sizeof(rasm_focus_border_uniforms) == 40U");
static_assert(alignof(rasm_focus_border_uniforms) == 8U, "alignof(rasm_focus_border_uniforms) == 8U");
static_assert(__builtin_offsetof(rasm_focus_border_uniforms, viewport) == 0U, "__builtin_offsetof(rasm_focus_border_uniforms, viewport) == 0U");
static_assert(__builtin_offsetof(rasm_focus_border_uniforms, time) == 16U, "__builtin_offsetof(rasm_focus_border_uniforms, time) == 16U");
static_assert(__builtin_offsetof(rasm_focus_border_uniforms, hdr_boost) == 20U, "__builtin_offsetof(rasm_focus_border_uniforms, hdr_boost) == 20U");
static_assert(__builtin_offsetof(rasm_focus_border_uniforms, rail_width) == 24U, "__builtin_offsetof(rasm_focus_border_uniforms, rail_width) == 24U");
static_assert(__builtin_offsetof(rasm_focus_border_uniforms, sheen_width) == 28U, "__builtin_offsetof(rasm_focus_border_uniforms, sheen_width) == 28U");
static_assert(__builtin_offsetof(rasm_focus_border_uniforms, style) == 32U, "__builtin_offsetof(rasm_focus_border_uniforms, style) == 32U");
static_assert(__builtin_offsetof(rasm_focus_border_uniforms, flags) == 36U, "__builtin_offsetof(rasm_focus_border_uniforms, flags) == 36U");

static_assert(sizeof(rasm_focus_border_instance) == 112U, "sizeof(rasm_focus_border_instance) == 112U");
static_assert(alignof(rasm_focus_border_instance) == 16U, "alignof(rasm_focus_border_instance) == 16U");
static_assert(__builtin_offsetof(rasm_focus_border_instance, bounds) == 0U, "__builtin_offsetof(rasm_focus_border_instance, bounds) == 0U");
static_assert(__builtin_offsetof(rasm_focus_border_instance, corner_radii) == 16U, "__builtin_offsetof(rasm_focus_border_instance, corner_radii) == 16U");
static_assert(__builtin_offsetof(rasm_focus_border_instance, primary_color) == 32U, "__builtin_offsetof(rasm_focus_border_instance, primary_color) == 32U");
static_assert(__builtin_offsetof(rasm_focus_border_instance, secondary_color) == 48U, "__builtin_offsetof(rasm_focus_border_instance, secondary_color) == 48U");
static_assert(__builtin_offsetof(rasm_focus_border_instance, glow_color) == 64U, "__builtin_offsetof(rasm_focus_border_instance, glow_color) == 64U");
static_assert(__builtin_offsetof(rasm_focus_border_instance, thickness) == 80U, "__builtin_offsetof(rasm_focus_border_instance, thickness) == 80U");
static_assert(__builtin_offsetof(rasm_focus_border_instance, glow_radius) == 84U, "__builtin_offsetof(rasm_focus_border_instance, glow_radius) == 84U");
static_assert(__builtin_offsetof(rasm_focus_border_instance, progress) == 88U, "__builtin_offsetof(rasm_focus_border_instance, progress) == 88U");
static_assert(__builtin_offsetof(rasm_focus_border_instance, animation_speed) == 92U, "__builtin_offsetof(rasm_focus_border_instance, animation_speed) == 92U");
static_assert(__builtin_offsetof(rasm_focus_border_instance, rail_offset) == 96U, "__builtin_offsetof(rasm_focus_border_instance, rail_offset) == 96U");
static_assert(__builtin_offsetof(rasm_focus_border_instance, rail_span) == 100U, "__builtin_offsetof(rasm_focus_border_instance, rail_span) == 100U");
static_assert(__builtin_offsetof(rasm_focus_border_instance, alignment) == 104U, "__builtin_offsetof(rasm_focus_border_instance, alignment) == 104U");
static_assert(__builtin_offsetof(rasm_focus_border_instance, flags) == 108U, "__builtin_offsetof(rasm_focus_border_instance, flags) == 108U");

static_assert(sizeof(rasm_window_proxy_uniforms) == 96U, "sizeof(rasm_window_proxy_uniforms) == 96U");
static_assert(alignof(rasm_window_proxy_uniforms) == 16U, "alignof(rasm_window_proxy_uniforms) == 16U");
static_assert(__builtin_offsetof(rasm_window_proxy_uniforms, viewport) == 0U, "__builtin_offsetof(rasm_window_proxy_uniforms, viewport) == 0U");
static_assert(__builtin_offsetof(rasm_window_proxy_uniforms, rim_color) == 16U, "__builtin_offsetof(rasm_window_proxy_uniforms, rim_color) == 16U");
static_assert(__builtin_offsetof(rasm_window_proxy_uniforms, shadow_color) == 32U, "__builtin_offsetof(rasm_window_proxy_uniforms, shadow_color) == 32U");
static_assert(__builtin_offsetof(rasm_window_proxy_uniforms, burn_color) == 48U, "__builtin_offsetof(rasm_window_proxy_uniforms, burn_color) == 48U");
static_assert(__builtin_offsetof(rasm_window_proxy_uniforms, shadow_feather) == 64U, "__builtin_offsetof(rasm_window_proxy_uniforms, shadow_feather) == 64U");
static_assert(__builtin_offsetof(rasm_window_proxy_uniforms, rim_width) == 68U, "__builtin_offsetof(rasm_window_proxy_uniforms, rim_width) == 68U");
static_assert(__builtin_offsetof(rasm_window_proxy_uniforms, hdr_boost) == 72U, "__builtin_offsetof(rasm_window_proxy_uniforms, hdr_boost) == 72U");
static_assert(__builtin_offsetof(rasm_window_proxy_uniforms, burn_ember_width) == 76U, "__builtin_offsetof(rasm_window_proxy_uniforms, burn_ember_width) == 76U");
static_assert(__builtin_offsetof(rasm_window_proxy_uniforms, shadow_offset) == 80U, "__builtin_offsetof(rasm_window_proxy_uniforms, shadow_offset) == 80U");
static_assert(__builtin_offsetof(rasm_window_proxy_uniforms, mode) == 88U, "__builtin_offsetof(rasm_window_proxy_uniforms, mode) == 88U");
static_assert(__builtin_offsetof(rasm_window_proxy_uniforms, flags) == 92U, "__builtin_offsetof(rasm_window_proxy_uniforms, flags) == 92U");

static_assert(sizeof(rasm_window_proxy_instance) == 96U, "sizeof(rasm_window_proxy_instance) == 96U");
static_assert(alignof(rasm_window_proxy_instance) == 16U, "alignof(rasm_window_proxy_instance) == 16U");
static_assert(__builtin_offsetof(rasm_window_proxy_instance, bounds) == 0U, "__builtin_offsetof(rasm_window_proxy_instance, bounds) == 0U");
static_assert(__builtin_offsetof(rasm_window_proxy_instance, target_bounds) == 16U, "__builtin_offsetof(rasm_window_proxy_instance, target_bounds) == 16U");
static_assert(__builtin_offsetof(rasm_window_proxy_instance, uv_bounds) == 32U, "__builtin_offsetof(rasm_window_proxy_instance, uv_bounds) == 32U");
static_assert(__builtin_offsetof(rasm_window_proxy_instance, corner_radii) == 48U, "__builtin_offsetof(rasm_window_proxy_instance, corner_radii) == 48U");
static_assert(__builtin_offsetof(rasm_window_proxy_instance, progress) == 64U, "__builtin_offsetof(rasm_window_proxy_instance, progress) == 64U");
static_assert(__builtin_offsetof(rasm_window_proxy_instance, opacity) == 68U, "__builtin_offsetof(rasm_window_proxy_instance, opacity) == 68U");
static_assert(__builtin_offsetof(rasm_window_proxy_instance, pixel_block_size) == 72U, "__builtin_offsetof(rasm_window_proxy_instance, pixel_block_size) == 72U");
static_assert(__builtin_offsetof(rasm_window_proxy_instance, edge_peek_extent) == 76U, "__builtin_offsetof(rasm_window_proxy_instance, edge_peek_extent) == 76U");
static_assert(__builtin_offsetof(rasm_window_proxy_instance, feather) == 80U, "__builtin_offsetof(rasm_window_proxy_instance, feather) == 80U");
static_assert(__builtin_offsetof(rasm_window_proxy_instance, shadow_pad) == 84U, "__builtin_offsetof(rasm_window_proxy_instance, shadow_pad) == 84U");
static_assert(__builtin_offsetof(rasm_window_proxy_instance, edge) == 88U, "__builtin_offsetof(rasm_window_proxy_instance, edge) == 88U");
static_assert(__builtin_offsetof(rasm_window_proxy_instance, flags) == 92U, "__builtin_offsetof(rasm_window_proxy_instance, flags) == 92U");
