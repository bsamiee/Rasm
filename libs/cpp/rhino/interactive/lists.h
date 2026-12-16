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

// --- [HOST_VALUES]

typedef int32_t rasm_rhino_arrow_type;

typedef uint8_t rasm_rhino_angle_format;

typedef int32_t rasm_rhino_point_style;

typedef int32_t rasm_rhino_gradient_type;

typedef uint8_t rasm_rhino_font_weight;

typedef uint8_t rasm_rhino_font_style;

typedef uint8_t rasm_rhino_font_stretch;

typedef uint8_t rasm_rhino_text_horizontal_alignment;

typedef uint8_t rasm_rhino_text_vertical_alignment;

typedef int32_t rasm_rhino_lighting_schema;

typedef int32_t rasm_rhino_active_space;

// --- [PARAMETERS]

typedef enum rasm_rhino_operation_kind : uint32_t {
    rasm_rhino_operation_kind_constant,
    rasm_rhino_operation_kind_component,
    rasm_rhino_operation_kind_initial,
    rasm_rhino_operation_kind_requested,
    rasm_rhino_operation_kind_placed,
    rasm_rhino_operation_kind_point_at,
    rasm_rhino_operation_kind_state,
    rasm_rhino_operation_kind_modifier,
    rasm_rhino_operation_kind_point_size,
    rasm_rhino_operation_kind_add,
    rasm_rhino_operation_kind_subtract,
    rasm_rhino_operation_kind_multiply,
    rasm_rhino_operation_kind_divide,
    rasm_rhino_operation_kind_power,
    rasm_rhino_operation_kind_logarithm,
    rasm_rhino_operation_kind_minimum,
    rasm_rhino_operation_kind_maximum,
    rasm_rhino_operation_kind_less,
    rasm_rhino_operation_kind_equal,
    rasm_rhino_operation_kind_cosine,
    rasm_rhino_operation_kind_sine,
    rasm_rhino_operation_kind_arctangent
} rasm_rhino_operation_kind;

typedef enum __attribute__((flag_enum)) rasm_rhino_component_flags : uint32_t {
    rasm_rhino_component_flags_none = 0U,
    rasm_rhino_component_flags_adaptive = 1U << 0U,
    rasm_rhino_component_flags_locked = 1U << 1U,
    rasm_rhino_component_flags_mirrored = 1U << 2U
} rasm_rhino_component_flags;

typedef enum rasm_rhino_scale_curve_kind : uint32_t {
    rasm_rhino_scale_curve_kind_linear,
    rasm_rhino_scale_curve_kind_logarithmic,
    rasm_rhino_scale_curve_kind_symmetric_logarithmic,
    rasm_rhino_scale_curve_kind_power,
    rasm_rhino_scale_curve_kind_periodic
} rasm_rhino_scale_curve_kind;

// --- [FORMATS]

typedef enum rasm_rhino_format_kind : uint32_t {
    rasm_rhino_format_kind_length,
    rasm_rhino_format_kind_angle,
    rasm_rhino_format_kind_number,
    rasm_rhino_format_kind_split,
    rasm_rhino_format_kind_item
} rasm_rhino_format_kind;

// --- [MOTIONS]

typedef enum rasm_rhino_motion_kind : uint32_t {
    rasm_rhino_motion_kind_translate,
    rasm_rhino_motion_kind_rotate,
    rasm_rhino_motion_kind_scale,
    rasm_rhino_motion_kind_along,
    rasm_rhino_motion_kind_outward
} rasm_rhino_motion_kind;

typedef enum __attribute__((flag_enum)) rasm_rhino_rail_flags : uint32_t { rasm_rhino_rail_flags_none = 0U, rasm_rhino_rail_flags_by_length = 1U << 0U } rasm_rhino_rail_flags;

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

// --- [STYLES]

typedef enum rasm_rhino_style_state : uint32_t {
    rasm_rhino_style_state_idle,
    rasm_rhino_style_state_hover,
    rasm_rhino_style_state_pressed,
    rasm_rhino_style_state_selected,
    rasm_rhino_style_state_focused,
    rasm_rhino_style_state_disabled,
    rasm_rhino_style_state_faulted
} rasm_rhino_style_state;

typedef enum __attribute__((flag_enum)) rasm_rhino_style_flags : uint32_t { rasm_rhino_style_flags_none = 0U, rasm_rhino_style_flags_uppercase = 1U << 0U } rasm_rhino_style_flags;

typedef enum rasm_rhino_easing : uint32_t {
    rasm_rhino_easing_bezier,
    rasm_rhino_easing_linear,
    rasm_rhino_easing_ease_in,
    rasm_rhino_easing_ease_out,
    rasm_rhino_easing_ease_in_out,
    rasm_rhino_easing_spring,
    rasm_rhino_easing_decay
} rasm_rhino_easing;

typedef enum rasm_rhino_reveal : uint32_t { rasm_rhino_reveal_always, rasm_rhino_reveal_engaged, rasm_rhino_reveal_held, rasm_rhino_reveal_near } rasm_rhino_reveal;

// --- [PRIMITIVES]

typedef enum __attribute__((flag_enum)) rasm_rhino_ruler_flags : uint32_t {
    rasm_rhino_ruler_flags_none = 0U,
    rasm_rhino_ruler_flags_labels = 1U << 0U,
    rasm_rhino_ruler_flags_left = 1U << 1U,
    rasm_rhino_ruler_flags_right = 1U << 2U,
    rasm_rhino_ruler_flags_faces_normal = 1U << 3U,
    rasm_rhino_ruler_flags_faces_plane = 1U << 4U,
    rasm_rhino_ruler_flags_aligned_labels = 1U << 5U,
    rasm_rhino_ruler_flags_snaps = 1U << 6U,
    rasm_rhino_ruler_flags_open = 1U << 7U
} rasm_rhino_ruler_flags;

typedef enum rasm_rhino_primitive_kind : uint32_t {
    rasm_rhino_primitive_kind_geometry,
    rasm_rhino_primitive_kind_point,
    rasm_rhino_primitive_kind_sector,
    rasm_rhino_primitive_kind_path,
    rasm_rhino_primitive_kind_ruler,
    rasm_rhino_primitive_kind_shape,
    rasm_rhino_primitive_kind_label,
    rasm_rhino_primitive_kind_image,
    rasm_rhino_primitive_kind_object
} rasm_rhino_primitive_kind;

typedef enum __attribute__((flag_enum)) rasm_rhino_label_flags : uint32_t { rasm_rhino_label_flags_none = 0U, rasm_rhino_label_flags_leads = 1U << 0U } rasm_rhino_label_flags;

typedef enum rasm_rhino_readout_kind : uint32_t { rasm_rhino_readout_kind_text, rasm_rhino_readout_kind_value, rasm_rhino_readout_kind_displacement } rasm_rhino_readout_kind;

typedef enum rasm_rhino_shape_kind : uint32_t { rasm_rhino_shape_kind_box, rasm_rhino_shape_kind_plane, rasm_rhino_shape_kind_ellipsoid, rasm_rhino_shape_kind_cylinder } rasm_rhino_shape_kind;

typedef enum __attribute__((flag_enum)) rasm_rhino_shape_flags : uint32_t {
    rasm_rhino_shape_flags_none = 0U,
    rasm_rhino_shape_flags_capped = 1U << 0U,
    rasm_rhino_shape_flags_normal_forward = 1U << 1U,
    rasm_rhino_shape_flags_normal_backward = 1U << 2U
} rasm_rhino_shape_flags;

typedef enum __attribute__((flag_enum)) rasm_rhino_path_flags : uint32_t {
    rasm_rhino_path_flags_none = 0U,
    rasm_rhino_path_flags_interpolated = 1U << 0U,
    rasm_rhino_path_flags_closed = 1U << 1U
} rasm_rhino_path_flags;

// --- [POOLS]

typedef enum rasm_rhino_frame_kind : uint32_t { rasm_rhino_frame_kind_model, rasm_rhino_frame_kind_sized, rasm_rhino_frame_kind_facing } rasm_rhino_frame_kind;

typedef enum __attribute__((flag_enum)) rasm_rhino_part_flags : uint32_t { rasm_rhino_part_flags_none = 0U, rasm_rhino_part_flags_disabled = 1U << 0U } rasm_rhino_part_flags;

typedef enum __attribute__((flag_enum)) rasm_rhino_presence_flags : uint32_t {
    rasm_rhino_presence_flags_none = 0U,
    rasm_rhino_presence_flags_hidden = 1U << 0U,
    rasm_rhino_presence_flags_disabled = 1U << 1U,
    rasm_rhino_presence_flags_follows = 1U << 2U,
    rasm_rhino_presence_flags_dark = 1U << 3U,
    rasm_rhino_presence_flags_output = 1U << 4U,
    rasm_rhino_presence_flags_waits = 1U << 5U
} rasm_rhino_presence_flags;

typedef enum rasm_rhino_display_pool : uint32_t {
    rasm_rhino_display_pool_components,
    rasm_rhino_display_pool_landmarks,
    rasm_rhino_display_pool_values,
    rasm_rhino_display_pool_operations,
    rasm_rhino_display_pool_scalars,
    rasm_rhino_display_pool_pieces,
    rasm_rhino_display_pool_formats,
    rasm_rhino_display_pool_graduations,
    rasm_rhino_display_pool_stops,
    rasm_rhino_display_pool_gradients,
    rasm_rhino_display_pool_styles,
    rasm_rhino_display_pool_fonts,
    rasm_rhino_display_pool_readout_runs,
    rasm_rhino_display_pool_label_places,
    rasm_rhino_display_pool_rails,
    rasm_rhino_display_pool_motions,
    rasm_rhino_display_pool_joins,
    rasm_rhino_display_pool_snap_curves,
    rasm_rhino_display_pool_drags,
    rasm_rhino_display_pool_primitives,
    rasm_rhino_display_pool_parts,
    rasm_rhino_display_pool_objects,
    rasm_rhino_display_pool_texts,
    rasm_rhino_display_pool_characters,
    rasm_rhino_display_pool_geometries
} rasm_rhino_display_pool;

typedef enum rasm_rhino_display_event_kind : uint32_t {
    rasm_rhino_display_event_kind_moved,
    rasm_rhino_display_event_kind_dropped,
    rasm_rhino_display_event_kind_ran,
    rasm_rhino_display_event_kind_canceled,
    rasm_rhino_display_event_kind_transformed,
    rasm_rhino_display_event_kind_removed,
    rasm_rhino_display_event_kind_detached,
    rasm_rhino_display_event_kind_transforming,
    rasm_rhino_display_event_kind_grips_deleted
} rasm_rhino_display_event_kind;

// --- [MODELS] --------------------------------------------------------------------------

#pragma clang diagnostic push
#pragma clang diagnostic error "-Wpadded"

// --- [PARAMETERS]

typedef struct rasm_rhino_operation {
    double constant;
    uint32_t component;
    uint32_t axis;
    rasm_rhino_operation_kind kind;
    uint32_t reserved;
} rasm_rhino_operation;

typedef struct rasm_rhino_scalar {
    double constant;
    rasm_rhino_range program;
} rasm_rhino_scalar;

typedef struct rasm_rhino_place {
    rasm_rhino_scalar x;
    rasm_rhino_scalar y;
    rasm_rhino_scalar z;
} rasm_rhino_place;

typedef struct rasm_rhino_scale_curve {
    double parameter;
    rasm_rhino_scale_curve_kind kind;
    uint32_t reserved;
} rasm_rhino_scale_curve;

typedef struct rasm_rhino_landmark {
    double at;
    rasm_rhino_range name;
} rasm_rhino_landmark;

typedef struct rasm_rhino_component {
    rasm_rhino_scale_curve curve;
    rasm_rhino_interval range;
    rasm_rhino_interval soft;
    double increment;
    double origin;
    double whole;
    rasm_rhino_range rest;
    rasm_rhino_range landmarks;
    rasm_rhino_range low_refusal;
    rasm_rhino_range high_refusal;
    uint32_t format;
    rasm_rhino_component_flags flags;
} rasm_rhino_component;

typedef struct rasm_rhino_join {
    rasm_rhino_scalar when;
    uint32_t component;
    uint32_t reserved;
} rasm_rhino_join;

// --- [FORMATS]

typedef struct rasm_rhino_piece {
    double radix;
    rasm_rhino_range separator;
    int32_t padding;
    uint32_t reserved;
} rasm_rhino_piece;

typedef struct rasm_rhino_format {
    double factor;
    rasm_rhino_range items;
    rasm_rhino_range pieces;
    rasm_rhino_range suffix;
    rasm_rhino_range unset;
    int32_t digits;
    int32_t dimension;
    rasm_rhino_format_kind kind;
    rasm_rhino_angle_format angle;
    uint8_t reserved[3];
} rasm_rhino_format;

// --- [MOTIONS]

typedef struct rasm_rhino_rail {
    rasm_rhino_scale_curve curve;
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
    rasm_rhino_range joins;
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

// --- [STYLES]

typedef struct rasm_rhino_stop {
    rasm_rhino_scalar position;
    rasm_rhino_range color_components;
    rasm_rhino_color color;
    uint32_t reserved;
} rasm_rhino_stop;

typedef struct rasm_rhino_paint {
    rasm_rhino_scalar at;
    rasm_rhino_range stops;
    rasm_rhino_range color_components;
    rasm_rhino_color color;
    uint32_t reserved;
} rasm_rhino_paint;

typedef struct rasm_rhino_transition {
    double seconds;
    double x1;
    double y1;
    double x2;
    double y2;
    double bounce;
    double velocity;
    double rest;
    rasm_rhino_easing easing;
    uint32_t reserved;
} rasm_rhino_transition;

typedef struct rasm_rhino_state_style {
    rasm_rhino_paint fill;
    rasm_rhino_paint stroke;
    rasm_rhino_paint ink;
    rasm_rhino_paint halo;
    rasm_rhino_scalar width;
    rasm_rhino_scalar opacity;
    rasm_rhino_scalar extent;
    rasm_rhino_scalar inner;
    float corners[4];
    rasm_rhino_scalar font_size;
    rasm_rhino_transition transition;
    double halo_width;
    double dash_on;
    double dash_off;
} rasm_rhino_state_style;

typedef struct rasm_rhino_shadow {
    rasm_rhino_vector2d offset;
    double blur;
    rasm_rhino_handle image;
    uint32_t reserved;
} rasm_rhino_shadow;

typedef struct rasm_rhino_style {
    rasm_rhino_state_style states[rasm_rhino_style_state_faulted + 1];
    rasm_rhino_paint preview;
    rasm_rhino_shadow shadow;
    rasm_rhino_vector2d inset;
    rasm_rhino_interval fade;
    double approach;
    double cover;
    double gap;
    double pickbox_radius;
    double occluded_opacity;
    double inactive_opacity;
    double inactive_width;
    double ghosted_opacity;
    double tracking;
    uint32_t font;
    rasm_rhino_point_style point_style;
    rasm_rhino_style_flags flags;
    rasm_rhino_reveal reveal;
} rasm_rhino_style;

typedef struct rasm_rhino_font {
    rasm_rhino_range family;
    rasm_rhino_font_weight weight;
    rasm_rhino_font_style style;
    rasm_rhino_font_stretch stretch;
    uint8_t reserved;
} rasm_rhino_font;

typedef struct rasm_rhino_gradient {
    rasm_rhino_place from;
    rasm_rhino_place to;
    rasm_rhino_scalar repeat;
    rasm_rhino_range stops;
    rasm_rhino_gradient_type type;
    uint32_t reserved;
} rasm_rhino_gradient;

// --- [PRIMITIVES]

typedef struct rasm_rhino_graduation {
    double step;
    rasm_rhino_range marks;
    uint32_t format;
    uint32_t reserved;
} rasm_rhino_graduation;

typedef struct rasm_rhino_ruler {
    rasm_rhino_plane plane;
    rasm_rhino_scalar drawn_from;
    rasm_rhino_scalar drawn_to;
    rasm_rhino_range graduations;
    double spacing;
    double tick_spacing;
    double major;
    double medium;
    double minor;
    uint32_t rail;
    uint32_t label_style;
    rasm_rhino_ruler_flags flags;
    uint32_t reserved;
} rasm_rhino_ruler;

typedef struct rasm_rhino_readout_run {
    rasm_rhino_scalar value;
    rasm_rhino_scalar unless;
    rasm_rhino_range text;
    rasm_rhino_range font;
    uint32_t format;
    rasm_rhino_readout_kind kind;
} rasm_rhino_readout_run;

typedef struct rasm_rhino_sweep {
    rasm_rhino_interval horizontal;
    rasm_rhino_interval vertical;
    int32_t latitudes;
    int32_t longitudes;
    int32_t latitude_highlight;
    int32_t longitude_highlight;
} rasm_rhino_sweep;

typedef struct rasm_rhino_geometry_primitive {
    rasm_rhino_range texture;
    uint32_t geometry;
} rasm_rhino_geometry_primitive;

typedef struct rasm_rhino_sector {
    rasm_rhino_plane plane;
    rasm_rhino_place origin;
    rasm_rhino_scalar inner;
    rasm_rhino_scalar outer;
    rasm_rhino_scalar from;
    rasm_rhino_scalar to;
    rasm_rhino_arrow_type start_arrow;
    rasm_rhino_arrow_type end_arrow;
} rasm_rhino_sector;

typedef struct rasm_rhino_path {
    rasm_rhino_range places;
    rasm_rhino_range samples;
    rasm_rhino_range spans;
    int32_t degree;
    rasm_rhino_arrow_type start_arrow;
    rasm_rhino_arrow_type end_arrow;
    rasm_rhino_path_flags flags;
} rasm_rhino_path;

typedef struct rasm_rhino_shape {
    rasm_rhino_xform unit;
    rasm_rhino_sweep sweep;
    rasm_rhino_shape_kind kind;
    rasm_rhino_shape_flags flags;
} rasm_rhino_shape;

typedef struct rasm_rhino_label_place {
    rasm_rhino_vector2d offset;
    double cost;
    rasm_rhino_text_horizontal_alignment horizontal;
    rasm_rhino_text_vertical_alignment vertical;
    uint8_t reserved[6];
} rasm_rhino_label_place;

typedef struct rasm_rhino_label {
    rasm_rhino_place at;
    rasm_rhino_range readout;
    rasm_rhino_range along;
    rasm_rhino_range places;
    double most;
    int32_t priority;
    rasm_rhino_label_flags flags;
} rasm_rhino_label;

typedef struct rasm_rhino_image {
    rasm_rhino_place at;
    rasm_rhino_scalar width;
    rasm_rhino_scalar height;
    rasm_rhino_handle image;
    uint32_t reserved;
} rasm_rhino_image;

typedef union rasm_rhino_primitive_data {
    rasm_rhino_geometry_primitive geometry;
    rasm_rhino_place point;
    rasm_rhino_sector sector;
    rasm_rhino_path path;
    rasm_rhino_ruler ruler;
    rasm_rhino_shape shape;
    rasm_rhino_label label;
    rasm_rhino_image image;
    rasm_rhino_uuid object;
} rasm_rhino_primitive_data;

typedef struct rasm_rhino_primitive {
    rasm_rhino_primitive_data data;
    rasm_rhino_range fill;
    rasm_rhino_primitive_kind kind;
    uint32_t reserved;
} rasm_rhino_primitive;

// --- [POOLS]

typedef struct rasm_rhino_part {
    rasm_rhino_plane frame;
    rasm_rhino_place origin;
    rasm_rhino_place repeat_offset;
    rasm_rhino_scalar shown;
    rasm_rhino_scalar repeat;
    rasm_rhino_scalar repeat_rotation;
    rasm_rhino_input input;
    rasm_rhino_range primitives;
    rasm_rhino_range motions;
    rasm_rhino_range readout;
    rasm_rhino_range tooltip;
    rasm_rhino_range step;
    rasm_rhino_range scroll;
    rasm_rhino_range secondary;
    rasm_rhino_range click;
    uint32_t group;
    uint32_t style;
    uint32_t readout_style;
    uint32_t rank;
    rasm_rhino_frame_kind frame_kind;
    rasm_rhino_part_flags flags;
} rasm_rhino_part;

typedef struct rasm_rhino_span {
    const void* _Nullable data;
    size_t count;
} rasm_rhino_span;

typedef struct rasm_rhino_display_list {
    rasm_rhino_span pools[rasm_rhino_display_pool_geometries + 1];
    double scale;
    rasm_rhino_range singular;
    rasm_rhino_range plural;
    rasm_rhino_range frame;
    rasm_rhino_presence_flags presence;
    uint32_t alternate;
} rasm_rhino_display_list;

typedef struct rasm_rhino_refused_row {
    rasm_rhino_status status;
    rasm_rhino_display_pool pool;
    uint32_t row;
} rasm_rhino_refused_row;

typedef struct rasm_rhino_display_event {
    const double* _Nullable values;
    rasm_rhino_text text;
    void* _Nullable* _Nullable replacement;
    size_t value_count;
    rasm_rhino_xform xform;
    rasm_rhino_point point;
    rasm_rhino_object object;
    rasm_rhino_component_index component;
    uint32_t edit;
    rasm_rhino_display_event_kind kind;
    uint32_t held;
    const uint32_t* _Nullable parts;
    size_t part_count;
} rasm_rhino_display_event;

#pragma clang diagnostic pop

typedef struct rasm_rhino_display_callbacks {
    rasm_rhino_status (*on)(void* context, const rasm_rhino_display_event* event);
    void (*released)(void* context);
    void* context;
} rasm_rhino_display_callbacks;

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
