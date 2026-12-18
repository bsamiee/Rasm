#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/values/buffers.h"
#include "rhino/values/errors.h"
#include "rhino/values/geometry.h"
#include "rhino/values/identities.h"
#include "rhino/values/pixels.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef int32_t rhino_gumball_scale_mode;

typedef int32_t rhino_gumball_mode;

typedef enum __attribute__((flag_enum)) rhino_gumball_control_flags : uint32_t {
    rhino_gumball_control_flags_none = 0U,
    rhino_gumball_control_flags_relocate = 1U << 0U,
    rhino_gumball_control_flags_menu = 1U << 1U,
    rhino_gumball_control_flags_translate_x = 1U << 2U,
    rhino_gumball_control_flags_translate_y = 1U << 3U,
    rhino_gumball_control_flags_translate_z = 1U << 4U,
    rhino_gumball_control_flags_translate_xy = 1U << 5U,
    rhino_gumball_control_flags_translate_yz = 1U << 6U,
    rhino_gumball_control_flags_translate_zx = 1U << 7U,
    rhino_gumball_control_flags_rotate_x = 1U << 8U,
    rhino_gumball_control_flags_rotate_y = 1U << 9U,
    rhino_gumball_control_flags_rotate_z = 1U << 10U,
    rhino_gumball_control_flags_scale_x = 1U << 11U,
    rhino_gumball_control_flags_scale_y = 1U << 12U,
    rhino_gumball_control_flags_scale_z = 1U << 13U,
    rhino_gumball_control_flags_extrude_x = 1U << 14U,
    rhino_gumball_control_flags_extrude_y = 1U << 15U,
    rhino_gumball_control_flags_extrude_z = 1U << 16U
} rhino_gumball_control_flags;

typedef enum __attribute__((flag_enum)) rhino_gumball_menu_flags : uint32_t {
    rhino_gumball_menu_flags_none = 0U,
    rhino_gumball_menu_flags_relocate = 1U << 0U,
    rhino_gumball_menu_flags_snappy_on = 1U << 3U,
    rhino_gumball_menu_flags_snappy_off = 1U << 4U,
    rhino_gumball_menu_flags_reset = 1U << 6U,
    rhino_gumball_menu_flags_align_object = 1U << 8U,
    rhino_gumball_menu_flags_align_cplane = 1U << 9U,
    rhino_gumball_menu_flags_align_world = 1U << 10U,
    rhino_gumball_menu_flags_drag_strength = 1U << 11U,
    rhino_gumball_menu_flags_drag_strength_popup = 1U << 12U,
    rhino_gumball_menu_flags_auto_reset = 1U << 13U,
    rhino_gumball_menu_flags_align_view = 1U << 15U
} rhino_gumball_menu_flags;

typedef enum rhino_gumball_drag_kind : uint32_t { rhino_gumball_drag_kind_stepped, rhino_gumball_drag_kind_whole } rhino_gumball_drag_kind;

typedef enum rhino_gumball_object_snap : uint32_t { rhino_gumball_object_snap_host, rhino_gumball_object_snap_off, rhino_gumball_object_snap_on } rhino_gumball_object_snap;

typedef enum rhino_gumball_drag_style : uint32_t { rhino_gumball_drag_style_host, rhino_gumball_drag_style_smooth, rhino_gumball_drag_style_snappy } rhino_gumball_drag_style;

// --- [MODELS] --------------------------------------------------------------------------

// --- [FRAMES]

typedef struct rhino_gumball_frame {
    rhino_plane plane;
    rhino_vector scale_grip_distance;
    rhino_gumball_scale_mode scale_mode;
    uint32_t reserved;
} rhino_gumball_frame;

// --- [DRAGS]

typedef struct rhino_gumball_sizes {
    int32_t radius;
    int32_t tip_length;
    int32_t tip_width;
    int32_t scale_handle_size;
    int32_t plane_location;
    int32_t plane_size;
    int32_t axis_thickness;
    int32_t arc_thickness;
    int32_t menu_ball_location;
    int32_t menu_ball_size;
    double plane_visibility_angle;
    int32_t extrude_ball_size;
    uint32_t reserved;
} rhino_gumball_sizes;

typedef struct rhino_gumball_appearance {
    rhino_gumball_sizes sizes;
    rhino_color x_axis_color;
    rhino_color y_axis_color;
    rhino_color z_axis_color;
    rhino_color menu_ball_color;
    rhino_gumball_control_flags controls;
    int32_t free_translate;
    uint32_t cut_axes;
    uint32_t extend_axes;
} rhino_gumball_appearance;

typedef struct rhino_gumball_drag {
    rhino_gumball_frame frame;
    rhino_xform xform;
    rhino_gumball_mode mode;
    int32_t direction;
    uint32_t relocating;
    uint32_t reserved;
} rhino_gumball_drag;

typedef struct rhino_gumball_preview {
    rhino_status (*_Nullable update)(void* _Nullable context, const rhino_gumball_drag* drag);
    rhino_status (*_Nullable draw)(void* _Nullable context, void* pipeline);
    void* _Nullable context;
} rhino_gumball_preview;

typedef struct rhino_gumball {
    rhino_gumball_frame frame;
    rhino_gumball_appearance appearance;
    const rhino_uuid* _Nullable objects;
    const rhino_vector* _Nullable directions;
    size_t object_count;
    size_t direction_count;
    double move_step;
    double turn_step;
    double scale_step;
    uint32_t document;
    rhino_gumball_menu_flags menu;
    rhino_gumball_drag_kind kind;
    rhino_gumball_object_snap object_snap;
    rhino_gumball_drag_style style;
    bool prefer_geometry;
    uint8_t reserved[3];
    rhino_gumball_preview preview;
    const rhino_xform* _Nullable pre_transform;
    rhino_text prompt;
} rhino_gumball;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rhino_status rhino_gumball_frame_read(uint32_t document, const rhino_uuid* _Nullable objects, size_t object_count, const rhino_plane* _Nullable plane, rhino_gumball_frame* frame);

[[gnu::nothrow]] rhino_status rhino_gumball_drag_run(const rhino_gumball* gumball, rhino_gumball_drag* drag, rhino_rows command_text);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
