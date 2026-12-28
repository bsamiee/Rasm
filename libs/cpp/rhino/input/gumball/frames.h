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

// --- [FRAMES]

typedef enum rhino_gumball_basis : uint32_t {
    rhino_gumball_basis_object,
    rhino_gumball_basis_geometry,
    rhino_gumball_basis_world,
    rhino_gumball_basis_construction,
    rhino_gumball_basis_view
} rhino_gumball_basis;

typedef struct rhino_gumball_frame {
    rhino_plane plane;
    rhino_vector scale_grip_distance;
    rhino_gumball_scale_mode scale_mode;
    uint32_t reserved;
} rhino_gumball_frame;

typedef struct rhino_gumball_subject {
    rhino_object_component target;
    uint32_t runtime_serial;
} rhino_gumball_subject;

typedef struct rhino_gumball_placement {
    const rhino_gumball_subject* _Nullable subjects;
    size_t subject_count;
    const size_t* _Nullable reference_index;
    const rhino_plane* _Nullable plane;
    const rhino_point* _Nullable pivot;
    const rhino_gumball_scale_mode* _Nullable scale_mode;
    rhino_vector scale_distance;
    rhino_uuid viewport;
    uint32_t document;
    rhino_gumball_basis basis;
    uint32_t scale_axes;
    bool center_on_bounds;
    bool individual;
    uint8_t reserved[2];
} rhino_gumball_placement;

typedef struct rhino_gumball_placed_frame {
    rhino_gumball_frame frame;
    rhino_bounding_box local_bounds;
} rhino_gumball_placed_frame;

typedef struct rhino_gumball_directions {
    rhino_vector east;
    rhino_vector west;
    rhino_vector north;
    rhino_vector south;
    rhino_vector normal;
    const rhino_vector* _Nullable edges;
    size_t edge_count;
    int32_t active_edge;
    uint32_t reserved;
} rhino_gumball_directions;

// --- [APPEARANCE]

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

// --- [DRAGS]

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

typedef enum rhino_gumball_action : uint32_t {
    rhino_gumball_action_rest,
    rhino_gumball_action_translate,
    rhino_gumball_action_rotate,
    rhino_gumball_action_scale,
    rhino_gumball_action_extrude,
    rhino_gumball_action_cut,
    rhino_gumball_action_extend,
    rhino_gumball_action_loft
} rhino_gumball_action;

typedef enum __attribute__((flag_enum)) rhino_gumball_edit_flags : uint32_t {
    rhino_gumball_edit_flags_none = 0U,
    rhino_gumball_edit_flags_copy = 1U << 0U,
    rhino_gumball_edit_flags_separate = 1U << 1U,
    rhino_gumball_edit_flags_open = 1U << 2U,
    rhino_gumball_edit_flags_both_sides = 1U << 3U,
    rhino_gumball_edit_flags_boss = 1U << 4U,
    rhino_gumball_edit_flags_split = 1U << 5U
} rhino_gumball_edit_flags;

typedef enum rhino_gumball_direction_kind : uint32_t { rhino_gumball_direction_kind_none, rhino_gumball_direction_kind_compass, rhino_gumball_direction_kind_edge } rhino_gumball_direction_kind;

typedef struct rhino_gumball_drag {
    rhino_gumball_frame frame;
    rhino_xform xform;
    rhino_gumball_mode mode;
    int32_t direction;
    uint32_t relocating;
    uint32_t reserved;
    rhino_gumball_frame baseline;
    rhino_xform prior;
    rhino_xform delta;
    rhino_uuid viewport;
    rhino_vector displacement;
    rhino_vector factors;
    rhino_vector along;
    double radians;
    rhino_gumball_action action;
    rhino_gumball_edit_flags edits;
    rhino_gumball_direction_kind direction_kind;
    int32_t direction_slot;
} rhino_gumball_drag;

typedef struct rhino_gumball_preview {
    rhino_status (*_Nullable update)(void* _Nullable context, const rhino_gumball_drag* drag);
    rhino_status (*_Nullable draw)(void* _Nullable context, void* pipeline);
    void* _Nullable context;
} rhino_gumball_preview;

typedef struct rhino_gumball_drag_scope {
    rhino_uuid viewport;
    const rhino_gumball_subject* _Nullable subjects;
    size_t subject_count;
    const rhino_gumball_directions* _Nullable uvn;
    uint32_t scale_axes;
    bool measure_scale;
    bool geometry_actions;
    uint8_t reserved[2];
} rhino_gumball_drag_scope;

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
    const rhino_gumball_drag_scope* _Nullable scope;
} rhino_gumball;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rhino_status rhino_gumball_frame_read(uint32_t document, const rhino_uuid* _Nullable objects, size_t object_count, const rhino_plane* _Nullable plane, rhino_gumball_frame* frame);

[[gnu::nothrow]] rhino_status rhino_gumball_placement_read(const rhino_gumball_placement* placement, rhino_rows frames);

[[gnu::nothrow]] rhino_status rhino_gumball_frame_xform(const rhino_gumball_frame* from, const rhino_gumball_frame* to, rhino_gumball_scale_mode mode, rhino_xform* transform);

[[gnu::nothrow]] rhino_status rhino_gumball_drag_run(const rhino_gumball* gumball, rhino_gumball_drag* drag, rhino_rows command_text);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
