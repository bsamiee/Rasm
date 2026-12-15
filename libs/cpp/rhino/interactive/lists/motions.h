#pragma once

#include <stdint.h>

#include "rhino/interactive/lists/scalars.h"
#include "rhino/values/records.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum rasm_rhino_motion_kind : uint32_t { rasm_rhino_motion_kind_translate, rasm_rhino_motion_kind_rotate, rasm_rhino_motion_kind_scale, rasm_rhino_motion_kind_along } rasm_rhino_motion_kind;

typedef enum __attribute__((flag_enum)) rasm_rhino_rail_flags : uint32_t {
    rasm_rhino_rail_flags_none = 0U,
    rasm_rhino_rail_flags_by_length = 1U << 0U,
    rasm_rhino_rail_flags_logarithmic = 1U << 1U
} rasm_rhino_rail_flags;

typedef enum __attribute__((flag_enum)) rasm_rhino_motion_flags : uint32_t {
    rasm_rhino_motion_flags_none = 0U,
    rasm_rhino_motion_flags_follows_tangent = 1U << 0U,
    rasm_rhino_motion_flags_grip_frame = 1U << 1U
} rasm_rhino_motion_flags;

typedef enum rasm_rhino_constraint_kind : uint32_t {
    rasm_rhino_constraint_kind_none,
    rasm_rhino_constraint_kind_line,
    rasm_rhino_constraint_kind_arc,
    rasm_rhino_constraint_kind_circle,
    rasm_rhino_constraint_kind_plane,
    rasm_rhino_constraint_kind_sphere,
    rasm_rhino_constraint_kind_cylinder,
    rasm_rhino_constraint_kind_geometry,
    rasm_rhino_constraint_kind_construction_plane,
    rasm_rhino_constraint_kind_target_plane,
    rasm_rhino_constraint_kind_virtual_plane
} rasm_rhino_constraint_kind;

typedef enum rasm_rhino_input_kind : uint32_t {
    rasm_rhino_input_kind_passive,
    rasm_rhino_input_kind_press,
    rasm_rhino_input_kind_choose,
    rasm_rhino_input_kind_hold,
    rasm_rhino_input_kind_enclose,
    rasm_rhino_input_kind_carry
} rasm_rhino_input_kind;

typedef enum __attribute__((flag_enum)) rasm_rhino_drag_flags : uint32_t {
    rasm_rhino_drag_flags_none = 0U,
    rasm_rhino_drag_flags_object_snap = 1U << 0U,
    rasm_rhino_drag_flags_ortho = 1U << 1U,
    rasm_rhino_drag_flags_tracking_line = 1U << 2U,
    rasm_rhino_drag_flags_from = 1U << 3U,
    rasm_rhino_drag_flags_tab = 1U << 4U,
    rasm_rhino_drag_flags_curve_marks = 1U << 5U,
    rasm_rhino_drag_flags_through_base = 1U << 6U,
    rasm_rhino_drag_flags_projects_snaps = 1U << 7U,
    rasm_rhino_drag_flags_off_object = 1U << 8U,
    rasm_rhino_drag_flags_draw_bounds = 1U << 9U,
    rasm_rhino_drag_flags_shaded_meshes = 1U << 10U
} rasm_rhino_drag_flags;

typedef enum rasm_rhino_snap_curve_extent : uint32_t { rasm_rhino_snap_curve_extent_segment, rasm_rhino_snap_curve_extent_infinite, rasm_rhino_snap_curve_extent_ray } rasm_rhino_snap_curve_extent;

typedef enum __attribute__((flag_enum)) rasm_rhino_snap_curve_flags : uint32_t {
    rasm_rhino_snap_curve_flags_none = 0U,
    rasm_rhino_snap_curve_flags_near = 1U << 0U,
    rasm_rhino_snap_curve_flags_tangent = 1U << 1U,
    rasm_rhino_snap_curve_flags_perpendicular = 1U << 2U,
    rasm_rhino_snap_curve_flags_quadrant = 1U << 3U,
    rasm_rhino_snap_curve_flags_drawn = 1U << 4U
} rasm_rhino_snap_curve_flags;

typedef enum __attribute__((flag_enum)) rasm_rhino_inference_flags : uint32_t {
    rasm_rhino_inference_flags_none = 0U,
    rasm_rhino_inference_flags_ortho = 1U << 0U,
    rasm_rhino_inference_flags_tangent = 1U << 1U,
    rasm_rhino_inference_flags_perpendicular = 1U << 2U,
    rasm_rhino_inference_flags_tangent_parallel = 1U << 3U,
    rasm_rhino_inference_flags_perpendicular_parallel = 1U << 4U,
    rasm_rhino_inference_flags_guide = 1U << 5U,
    rasm_rhino_inference_flags_constraint = 1U << 6U
} rasm_rhino_inference_flags;

// --- [MODELS] --------------------------------------------------------------------------

#pragma clang diagnostic push
#pragma clang diagnostic error "-Wpadded"

typedef struct rasm_rhino_rail {
    rasm_rhino_scalar from;
    rasm_rhino_scalar to;
    rasm_rhino_range places;
    uint32_t geometry;
    int32_t degree;
    rasm_rhino_rail_flags flags;
    uint32_t reserved;
} rasm_rhino_rail;

typedef struct rasm_rhino_motion {
    rasm_rhino_plane plane;
    rasm_rhino_place origin;
    rasm_rhino_range spans;
    rasm_rhino_range components;
    uint32_t rail;
    uint32_t axes;
    rasm_rhino_motion_kind kind;
    rasm_rhino_motion_flags flags;
} rasm_rhino_motion;

typedef union rasm_rhino_constraint_data {
    rasm_rhino_line line;
    rasm_rhino_arc arc;
    rasm_rhino_circle circle;
    rasm_rhino_plane plane;
    rasm_rhino_sphere sphere;
    rasm_rhino_cylinder cylinder;
    uint32_t geometry;
} rasm_rhino_constraint_data;

typedef struct rasm_rhino_constraint {
    rasm_rhino_constraint_data data;
    double offset;
    int32_t wire_density;
    int32_t face;
    rasm_rhino_constraint_kind kind;
    uint32_t reserved;
} rasm_rhino_constraint;

typedef struct rasm_rhino_snap_curve {
    uint32_t rail;
    rasm_rhino_snap_curve_extent extent;
    rasm_rhino_snap_curve_flags flags;
    rasm_rhino_inference_flags inference;
} rasm_rhino_snap_curve;

typedef struct rasm_rhino_drag {
    rasm_rhino_constraint constraint;
    rasm_rhino_bounding_box draw_bounds;
    rasm_rhino_object_component base_object;
    rasm_rhino_range base;
    rasm_rhino_range distance;
    rasm_rhino_range motions;
    rasm_rhino_range limits;
    rasm_rhino_range joins;
    rasm_rhino_range snaps;
    rasm_rhino_range snap_points;
    rasm_rhino_range snap_curves;
    rasm_rhino_range construction_points;
    rasm_rhino_range previews;
    rasm_rhino_range pressure;
    int32_t elevator;
    rasm_rhino_drag_flags flags;
    rasm_rhino_object excluded;
} rasm_rhino_drag;

typedef struct rasm_rhino_input {
    double choice;
    rasm_rhino_range joins;
    rasm_rhino_range places;
    uint32_t drag;
    uint32_t component;
    uint32_t edit;
    uint32_t candidate_style;
    rasm_rhino_object_type onto;
    rasm_rhino_input_kind kind;
} rasm_rhino_input;

#pragma clang diagnostic pop

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
