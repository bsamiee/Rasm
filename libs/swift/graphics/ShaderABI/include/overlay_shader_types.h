#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <simd/vector_types.h>
#include <stdint.h>
#endif

// --- [TYPES] ---------------------------------------------------------------------------

#pragma clang assume_nonnull begin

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
    simd_float2 sector_arc;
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

static_assert(sizeof(rasm_overlay_viewport) == 16U, "rasm_overlay_viewport size");
static_assert(__builtin_offsetof(rasm_overlay_viewport, pixel_scale) == 8U, "rasm_overlay_viewport pixel_scale offset");

static_assert(sizeof(rasm_radial_menu_uniforms) == 176U, "rasm_radial_menu_uniforms size");
static_assert(__builtin_offsetof(rasm_radial_menu_uniforms, center) == 80U, "rasm_radial_menu_uniforms center offset");
static_assert(__builtin_offsetof(rasm_radial_menu_uniforms, time) == 112U, "rasm_radial_menu_uniforms time offset");
static_assert(__builtin_offsetof(rasm_radial_menu_uniforms, entry_scale) == 156U, "rasm_radial_menu_uniforms entry_scale offset");
static_assert(__builtin_offsetof(rasm_radial_menu_uniforms, ring_index) == 160U, "rasm_radial_menu_uniforms ring_index offset");

static_assert(sizeof(rasm_zone_pass_uniforms) == 80U, "rasm_zone_pass_uniforms size");
static_assert(__builtin_offsetof(rasm_zone_pass_uniforms, morph_k) == 48U, "rasm_zone_pass_uniforms morph_k offset");
static_assert(__builtin_offsetof(rasm_zone_pass_uniforms, zone_offset) == 64U, "rasm_zone_pass_uniforms zone_offset offset");

static_assert(sizeof(rasm_zone_instance) == 112U, "rasm_zone_instance size");
static_assert(__builtin_offsetof(rasm_zone_instance, border_width) == 80U, "rasm_zone_instance border_width offset");
static_assert(__builtin_offsetof(rasm_zone_instance, halo_width) == 92U, "rasm_zone_instance halo_width offset");
static_assert(__builtin_offsetof(rasm_zone_instance, shadow_offset) == 104U, "rasm_zone_instance shadow_offset offset");

static_assert(sizeof(rasm_tiling_guide_instance) == 80U, "rasm_tiling_guide_instance size");
static_assert(__builtin_offsetof(rasm_tiling_guide_instance, pointer) == 48U, "rasm_tiling_guide_instance pointer offset");
static_assert(__builtin_offsetof(rasm_tiling_guide_instance, kind) == 72U, "rasm_tiling_guide_instance kind offset");

static_assert(sizeof(rasm_focus_border_uniforms) == 40U, "rasm_focus_border_uniforms size");
static_assert(__builtin_offsetof(rasm_focus_border_uniforms, time) == 16U, "rasm_focus_border_uniforms time offset");
static_assert(__builtin_offsetof(rasm_focus_border_uniforms, style) == 32U, "rasm_focus_border_uniforms style offset");

static_assert(sizeof(rasm_focus_border_instance) == 112U, "rasm_focus_border_instance size");
static_assert(__builtin_offsetof(rasm_focus_border_instance, thickness) == 80U, "rasm_focus_border_instance thickness offset");
static_assert(__builtin_offsetof(rasm_focus_border_instance, alignment) == 104U, "rasm_focus_border_instance alignment offset");

static_assert(sizeof(rasm_window_proxy_uniforms) == 96U, "rasm_window_proxy_uniforms size");
static_assert(__builtin_offsetof(rasm_window_proxy_uniforms, shadow_feather) == 64U, "rasm_window_proxy_uniforms shadow_feather offset");
static_assert(__builtin_offsetof(rasm_window_proxy_uniforms, mode) == 88U, "rasm_window_proxy_uniforms mode offset");

static_assert(sizeof(rasm_window_proxy_instance) == 96U, "rasm_window_proxy_instance size");
static_assert(__builtin_offsetof(rasm_window_proxy_instance, progress) == 64U, "rasm_window_proxy_instance progress offset");
static_assert(__builtin_offsetof(rasm_window_proxy_instance, edge) == 88U, "rasm_window_proxy_instance edge offset");

#pragma clang assume_nonnull end
