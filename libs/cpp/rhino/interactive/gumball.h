#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/values/errors.h"
#include "rhino/values/records.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef int32_t rasm_rhino_gumball_scale_mode;

typedef int32_t rasm_rhino_gumball_mode;

typedef enum __attribute__((flag_enum)) rasm_rhino_gumball_control_flags : uint32_t {
    rasm_rhino_gumball_control_flags_none = 0U,
    rasm_rhino_gumball_control_flags_relocate = 1U << 0U,
    rasm_rhino_gumball_control_flags_menu = 1U << 1U,
    rasm_rhino_gumball_control_flags_translate_x = 1U << 2U,
    rasm_rhino_gumball_control_flags_translate_y = 1U << 3U,
    rasm_rhino_gumball_control_flags_translate_z = 1U << 4U,
    rasm_rhino_gumball_control_flags_translate_xy = 1U << 5U,
    rasm_rhino_gumball_control_flags_translate_yz = 1U << 6U,
    rasm_rhino_gumball_control_flags_translate_zx = 1U << 7U,
    rasm_rhino_gumball_control_flags_rotate_x = 1U << 8U,
    rasm_rhino_gumball_control_flags_rotate_y = 1U << 9U,
    rasm_rhino_gumball_control_flags_rotate_z = 1U << 10U,
    rasm_rhino_gumball_control_flags_scale_x = 1U << 11U,
    rasm_rhino_gumball_control_flags_scale_y = 1U << 12U,
    rasm_rhino_gumball_control_flags_scale_z = 1U << 13U,
    rasm_rhino_gumball_control_flags_extrude_x = 1U << 14U,
    rasm_rhino_gumball_control_flags_extrude_y = 1U << 15U,
    rasm_rhino_gumball_control_flags_extrude_z = 1U << 16U
} rasm_rhino_gumball_control_flags;

typedef enum __attribute__((flag_enum)) rasm_rhino_gumball_menu_flags : uint32_t {
    rasm_rhino_gumball_menu_flags_none = 0U,
    rasm_rhino_gumball_menu_flags_relocate = 1U << 0U,
    rasm_rhino_gumball_menu_flags_snappy_on = 1U << 3U,
    rasm_rhino_gumball_menu_flags_snappy_off = 1U << 4U,
    rasm_rhino_gumball_menu_flags_reset = 1U << 6U,
    rasm_rhino_gumball_menu_flags_align_object = 1U << 8U,
    rasm_rhino_gumball_menu_flags_align_cplane = 1U << 9U,
    rasm_rhino_gumball_menu_flags_align_world = 1U << 10U,
    rasm_rhino_gumball_menu_flags_drag_strength = 1U << 11U,
    rasm_rhino_gumball_menu_flags_drag_strength_popup = 1U << 12U,
    rasm_rhino_gumball_menu_flags_auto_reset = 1U << 13U,
    rasm_rhino_gumball_menu_flags_align_view = 1U << 15U
} rasm_rhino_gumball_menu_flags;

typedef enum rasm_rhino_gumball_drag_kind : uint32_t { rasm_rhino_gumball_drag_kind_stepped, rasm_rhino_gumball_drag_kind_whole } rasm_rhino_gumball_drag_kind;

// --- [MODELS] --------------------------------------------------------------------------

// --- [FRAMES]

typedef struct rasm_rhino_gumball_frame {
    rasm_rhino_plane plane;
    rasm_rhino_vector scale_grip_distance;
    rasm_rhino_gumball_scale_mode scale_mode;
    uint32_t reserved;
} rasm_rhino_gumball_frame;

// --- [DRAGS]

typedef struct rasm_rhino_gumball_sizes {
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
} rasm_rhino_gumball_sizes;

typedef struct rasm_rhino_gumball_appearance {
    rasm_rhino_gumball_sizes sizes;
    rasm_rhino_color x_axis_color;
    rasm_rhino_color y_axis_color;
    rasm_rhino_color z_axis_color;
    rasm_rhino_color menu_ball_color;
    rasm_rhino_gumball_control_flags controls;
    int32_t free_translate;
    uint32_t cut_axes;
    uint32_t extend_axes;
} rasm_rhino_gumball_appearance;

typedef struct rasm_rhino_gumball {
    rasm_rhino_gumball_frame frame;
    rasm_rhino_gumball_appearance appearance;
    const rasm_rhino_uuid* _Nullable objects;
    const rasm_rhino_vector* _Nullable directions;
    size_t object_count;
    size_t direction_count;
    double move_step;
    double turn_step;
    uint32_t document;
    rasm_rhino_gumball_menu_flags menu;
    rasm_rhino_gumball_drag_kind kind;
    uint32_t reserved;
} rasm_rhino_gumball;

typedef struct rasm_rhino_gumball_drag {
    rasm_rhino_gumball_frame frame;
    rasm_rhino_xform xform;
    rasm_rhino_gumball_mode mode;
    int32_t direction;
} rasm_rhino_gumball_drag;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_gumball_frame_read(
    uint32_t document, const rasm_rhino_uuid* _Nullable objects, size_t object_count, const rasm_rhino_plane* _Nullable plane, rasm_rhino_gumball_frame* frame);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_gumball_drag_run(const rasm_rhino_gumball* gumball, rasm_rhino_gumball_drag* drag, rasm_rhino_rows command_text);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
