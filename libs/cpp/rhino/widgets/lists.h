#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/values/buffers.h"
#include "rhino/values/errors.h"
#include "rhino/values/geometry.h"
#include "rhino/values/identities.h"
#include "rhino/values/pixels.h"
#include "rhino/viewport/pipelines.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

#pragma clang diagnostic push
#pragma clang diagnostic error "-Wpadded"

// --- [TYPES] ---------------------------------------------------------------------------

// --- [ALIASES]

typedef int32_t rhino_arrow_type;

typedef uint8_t rhino_angle_format;

typedef int32_t rhino_point_style;

typedef int32_t rhino_gradient_type;

typedef uint8_t rhino_font_weight;

typedef uint8_t rhino_font_style;

typedef uint8_t rhino_font_stretch;

typedef uint8_t rhino_text_horizontal_alignment;

typedef uint8_t rhino_text_vertical_alignment;

typedef int32_t rhino_lighting_schema;

typedef int32_t rhino_active_space;

// --- [PARAMETERS]

typedef enum rhino_operation_kind : uint32_t {
    rhino_operation_kind_constant,
    rhino_operation_kind_component,
    rhino_operation_kind_initial,
    rhino_operation_kind_requested,
    rhino_operation_kind_placed,
    rhino_operation_kind_point_at,
    rhino_operation_kind_state,
    rhino_operation_kind_seen,
    rhino_operation_kind_modifier,
    rhino_operation_kind_point_size,
    rhino_operation_kind_add,
    rhino_operation_kind_subtract,
    rhino_operation_kind_multiply,
    rhino_operation_kind_divide,
    rhino_operation_kind_power,
    rhino_operation_kind_logarithm,
    rhino_operation_kind_minimum,
    rhino_operation_kind_maximum,
    rhino_operation_kind_less,
    rhino_operation_kind_equal,
    rhino_operation_kind_cosine,
    rhino_operation_kind_sine,
    rhino_operation_kind_arctangent,
    rhino_operation_kind_screen,
    rhino_operation_kind_proximity,
    rhino_operation_kind_taken,
    rhino_operation_kind_projected,
    rhino_operation_kind_viewport_point,
    rhino_operation_kind_state_weight
} rhino_operation_kind;

typedef struct rhino_operation {
    double constant;
    double ordinate;
    uint32_t component;
    uint32_t axis;
    rhino_operation_kind kind;
    uint32_t second;
} rhino_operation;

typedef struct rhino_scalar {
    double constant;
    rhino_range program;
} rhino_scalar;

typedef struct rhino_place {
    rhino_scalar x;
    rhino_scalar y;
    rhino_scalar z;
} rhino_place;

typedef enum rhino_scale_curve_kind : uint32_t {
    rhino_scale_curve_kind_linear,
    rhino_scale_curve_kind_logarithmic,
    rhino_scale_curve_kind_symmetric_logarithmic,
    rhino_scale_curve_kind_power,
    rhino_scale_curve_kind_periodic
} rhino_scale_curve_kind;

typedef struct rhino_scale_curve {
    double parameter;
    rhino_scale_curve_kind kind;
    uint32_t reserved;
} rhino_scale_curve;

typedef struct rhino_landmark {
    double at;
    rhino_range name;
} rhino_landmark;

typedef enum __attribute__((flag_enum)) rhino_component_flags : uint32_t {
    rhino_component_flags_none = 0U,
    rhino_component_flags_adaptive = 1U << 0U,
    rhino_component_flags_locked = 1U << 1U,
    rhino_component_flags_mirrored = 1U << 2U
} rhino_component_flags;

typedef struct rhino_component {
    rhino_scale_curve curve;
    rhino_interval range;
    rhino_interval soft;
    double increment;
    double origin;
    double whole;
    rhino_range rest;
    rhino_range landmarks;
    rhino_range low_refusal;
    rhino_range high_refusal;
    uint32_t format;
    rhino_component_flags flags;
    uint64_t id;
} rhino_component;

typedef struct rhino_join {
    rhino_scalar when;
    uint32_t component;
    uint32_t reserved;
} rhino_join;

// --- [FORMATS]

typedef enum rhino_format_kind : uint32_t { rhino_format_kind_length, rhino_format_kind_angle, rhino_format_kind_number, rhino_format_kind_split, rhino_format_kind_item } rhino_format_kind;

typedef struct rhino_piece {
    double radix;
    rhino_range separator;
    int32_t padding;
    uint32_t reserved;
} rhino_piece;

typedef struct rhino_format {
    double factor;
    rhino_range items;
    rhino_range pieces;
    rhino_range suffix;
    rhino_range unset;
    int32_t digits;
    int32_t dimension;
    rhino_format_kind kind;
    rhino_angle_format angle;
    uint8_t reserved[3];
} rhino_format;

// --- [MOTIONS]

typedef enum __attribute__((flag_enum)) rhino_rail_flags : uint32_t { rhino_rail_flags_none = 0U, rhino_rail_flags_by_length = 1U << 0U } rhino_rail_flags;

typedef enum __attribute__((flag_enum)) rhino_path_flags : uint32_t {
    rhino_path_flags_none = 0U,
    rhino_path_flags_interpolated = 1U << 0U,
    rhino_path_flags_closed = 1U << 1U,
    rhino_path_flags_screen_rectangle = 1U << 2U
} rhino_path_flags;

typedef struct rhino_rail_map {
    rhino_scale_curve curve;
    rhino_interval domain;
    rhino_scalar from;
    rhino_scalar to;
} rhino_rail_map;

typedef struct rhino_rail {
    rhino_scale_curve curve;
    rhino_scalar from;
    rhino_scalar to;
    rhino_range places;
    uint32_t geometry;
    int32_t degree;
    rhino_rail_flags flags;
    rhino_path_flags path_flags;
    rhino_range mappings;
} rhino_rail;

typedef enum rhino_motion_kind : uint32_t { rhino_motion_kind_translate, rhino_motion_kind_rotate, rhino_motion_kind_scale, rhino_motion_kind_along, rhino_motion_kind_outward } rhino_motion_kind;

typedef enum __attribute__((flag_enum)) rhino_motion_flags : uint32_t {
    rhino_motion_flags_none = 0U,
    rhino_motion_flags_follows_tangent = 1U << 0U,
    rhino_motion_flags_grip_frame = 1U << 1U,
    rhino_motion_flags_about_origin = 1U << 2U
} rhino_motion_flags;

typedef struct rhino_motion {
    rhino_plane plane;
    rhino_place origin;
    rhino_range spans;
    rhino_range components;
    uint32_t rail;
    uint32_t axes;
    rhino_motion_kind kind;
    rhino_motion_flags flags;
} rhino_motion;

typedef enum rhino_constraint_kind : uint32_t {
    rhino_constraint_kind_none,
    rhino_constraint_kind_line,
    rhino_constraint_kind_arc,
    rhino_constraint_kind_circle,
    rhino_constraint_kind_plane,
    rhino_constraint_kind_sphere,
    rhino_constraint_kind_cylinder,
    rhino_constraint_kind_geometry,
    rhino_constraint_kind_construction_plane,
    rhino_constraint_kind_target_plane,
    rhino_constraint_kind_virtual_plane
} rhino_constraint_kind;

typedef union rhino_constraint_data {
    rhino_line line;
    rhino_arc arc;
    rhino_circle circle;
    rhino_plane plane;
    rhino_sphere sphere;
    rhino_cylinder cylinder;
    uint32_t geometry;
} rhino_constraint_data;

typedef struct rhino_constraint {
    rhino_constraint_data data;
    double offset;
    int32_t wire_density;
    int32_t face;
    rhino_constraint_kind kind;
    uint32_t reserved;
} rhino_constraint;

typedef enum rhino_snap_curve_extent : uint32_t { rhino_snap_curve_extent_segment, rhino_snap_curve_extent_infinite, rhino_snap_curve_extent_ray } rhino_snap_curve_extent;

typedef enum __attribute__((flag_enum)) rhino_snap_curve_flags : uint32_t {
    rhino_snap_curve_flags_none = 0U,
    rhino_snap_curve_flags_near = 1U << 0U,
    rhino_snap_curve_flags_tangent = 1U << 1U,
    rhino_snap_curve_flags_perpendicular = 1U << 2U,
    rhino_snap_curve_flags_quadrant = 1U << 3U,
    rhino_snap_curve_flags_drawn = 1U << 4U
} rhino_snap_curve_flags;

typedef enum __attribute__((flag_enum)) rhino_inference_flags : uint32_t {
    rhino_inference_flags_none = 0U,
    rhino_inference_flags_ortho = 1U << 0U,
    rhino_inference_flags_tangent = 1U << 1U,
    rhino_inference_flags_perpendicular = 1U << 2U,
    rhino_inference_flags_tangent_parallel = 1U << 3U,
    rhino_inference_flags_perpendicular_parallel = 1U << 4U,
    rhino_inference_flags_guide = 1U << 5U,
    rhino_inference_flags_constraint = 1U << 6U
} rhino_inference_flags;

typedef struct rhino_snap_curve {
    uint32_t rail;
    rhino_snap_curve_extent extent;
    rhino_snap_curve_flags flags;
    rhino_inference_flags inference;
} rhino_snap_curve;

typedef enum __attribute__((flag_enum)) rhino_drag_flags : uint32_t {
    rhino_drag_flags_none = 0U,
    rhino_drag_flags_object_snap = 1U << 0U,
    rhino_drag_flags_ortho = 1U << 1U,
    rhino_drag_flags_tracking_line = 1U << 2U,
    rhino_drag_flags_from = 1U << 3U,
    rhino_drag_flags_tab = 1U << 4U,
    rhino_drag_flags_curve_marks = 1U << 5U,
    rhino_drag_flags_through_base = 1U << 6U,
    rhino_drag_flags_projects_snaps = 1U << 7U,
    rhino_drag_flags_off_object = 1U << 8U,
    rhino_drag_flags_draw_bounds = 1U << 9U,
    rhino_drag_flags_shaded_meshes = 1U << 10U,
    rhino_drag_flags_scrub = 1U << 11U,
    rhino_drag_flags_grid_snap = 1U << 12U,
    rhino_drag_flags_ruler_snap = 1U << 13U,
    rhino_drag_flags_free_ruler = 1U << 14U,
    rhino_drag_flags_portable = 1U << 15U
} rhino_drag_flags;

typedef struct rhino_drag {
    rhino_constraint constraint;
    rhino_bounding_box draw_bounds;
    rhino_object_component base_object;
    rhino_range base;
    rhino_range distance;
    rhino_range motions;
    rhino_range joins;
    rhino_range snap_points;
    rhino_range snap_curves;
    rhino_range construction_points;
    rhino_range previews;
    rhino_range pressure;
    int32_t elevator;
    rhino_drag_flags flags;
    rhino_object excluded;
} rhino_drag;

typedef enum rhino_input_kind : uint32_t {
    rhino_input_kind_passive,
    rhino_input_kind_press,
    rhino_input_kind_choose,
    rhino_input_kind_hold,
    rhino_input_kind_enclose,
    rhino_input_kind_carry
} rhino_input_kind;

typedef struct rhino_input {
    double choice;
    rhino_range joins;
    rhino_range places;
    uint32_t drag;
    uint32_t component;
    uint32_t edit;
    uint32_t candidate_style;
    rhino_object_type onto;
    rhino_input_kind kind;
} rhino_input;

// --- [STYLES]

typedef struct rhino_stop {
    rhino_scalar position;
    rhino_range color_components;
    rhino_color color;
    uint32_t reserved;
} rhino_stop;

typedef struct rhino_paint {
    rhino_scalar at;
    rhino_range stops;
    rhino_range color_components;
    rhino_color color;
    uint32_t reserved;
} rhino_paint;

typedef enum rhino_easing : uint32_t {
    rhino_easing_bezier,
    rhino_easing_linear,
    rhino_easing_ease_in,
    rhino_easing_ease_out,
    rhino_easing_ease_in_out,
    rhino_easing_spring,
    rhino_easing_decay
} rhino_easing;

typedef struct rhino_transition {
    double seconds;
    double x1;
    double y1;
    double x2;
    double y2;
    double bounce;
    double velocity;
    double rest;
    rhino_easing easing;
    uint32_t reserved;
} rhino_transition;

typedef struct rhino_state_style {
    rhino_paint fill;
    rhino_paint stroke;
    rhino_paint ink;
    rhino_paint halo;
    rhino_scalar width;
    rhino_scalar opacity;
    rhino_scalar extent;
    rhino_scalar inner;
    float corners[4];
    rhino_scalar font_size;
    uint32_t font;
    uint32_t reserved;
    rhino_transition transition;
    double halo_width;
    rhino_range dash;
} rhino_state_style;

typedef struct rhino_shadow {
    rhino_vector2d offset;
    double blur;
    rhino_handle image;
    uint32_t reserved;
} rhino_shadow;

typedef enum rhino_style_state : uint32_t {
    rhino_style_state_idle,
    rhino_style_state_hover,
    rhino_style_state_pressed,
    rhino_style_state_selected,
    rhino_style_state_focused,
    rhino_style_state_disabled,
    rhino_style_state_faulted
} rhino_style_state;

typedef enum __attribute__((flag_enum)) rhino_style_flags : uint32_t {
    rhino_style_flags_none = 0U,
    rhino_style_flags_uppercase = 1U << 0U,
    rhino_style_flags_taper = 1U << 1U,
    rhino_style_flags_add = 1U << 2U,
    rhino_style_flags_visible = 1U << 3U,
    rhino_style_flags_xray = 1U << 4U,
    rhino_style_flags_overlay = 1U << 5U
} rhino_style_flags;

typedef enum rhino_reveal : uint32_t { rhino_reveal_always, rhino_reveal_engaged, rhino_reveal_held, rhino_reveal_near } rhino_reveal;

typedef struct rhino_style {
    rhino_state_style states[rhino_style_state_faulted + 1];
    rhino_paint preview;
    rhino_shadow shadow;
    rhino_transition leave;
    rhino_vector2d inset;
    rhino_interval fade;
    rhino_interval approach;
    double cover;
    double gap;
    double pickbox_radius;
    double occluded_opacity;
    rhino_range occluded_dash;
    double inactive_opacity;
    double inactive_width;
    double ghosted_opacity;
    double tracking;
    float taper_position;
    float taper_thickness;
    float end_thickness;
    uint32_t font;
    rhino_point_style point_style;
    rhino_style_flags flags;
    rhino_reveal reveal;
    float point_rotation;
} rhino_style;

typedef struct rhino_font {
    rhino_range family;
    rhino_font_weight weight;
    rhino_font_style style;
    rhino_font_stretch stretch;
    uint8_t reserved;
} rhino_font;

typedef struct rhino_gradient {
    rhino_place from;
    rhino_place to;
    rhino_scalar repeat;
    rhino_range stops;
    rhino_gradient_type type;
    uint32_t reserved;
} rhino_gradient;

// --- [PRIMITIVES]

typedef struct rhino_graduation {
    double step;
    rhino_range marks;
    uint32_t format;
    uint32_t reserved;
} rhino_graduation;

typedef enum __attribute__((flag_enum)) rhino_ruler_flags : uint32_t {
    rhino_ruler_flags_none = 0U,
    rhino_ruler_flags_labels = 1U << 0U,
    rhino_ruler_flags_left = 1U << 1U,
    rhino_ruler_flags_right = 1U << 2U,
    rhino_ruler_flags_faces_normal = 1U << 3U,
    rhino_ruler_flags_faces_plane = 1U << 4U,
    rhino_ruler_flags_aligned_labels = 1U << 5U,
    rhino_ruler_flags_snaps = 1U << 6U,
    rhino_ruler_flags_open = 1U << 7U,
    rhino_ruler_flags_cells = 1U << 8U,
    rhino_ruler_flags_grid = 1U << 9U
} rhino_ruler_flags;

typedef struct rhino_ruler {
    rhino_plane plane;
    rhino_scalar drawn_from;
    rhino_scalar drawn_to;
    rhino_range graduations;
    double spacing;
    double tick_spacing;
    double major;
    double medium;
    double minor;
    double reach;
    double length;
    double strength;
    uint32_t rail;
    uint32_t label_style;
    rhino_interval across;
    double minor_width;
    double major_reach;
    double minor_reach;
    rhino_range component;
    rhino_ruler_flags flags;
    uint32_t reserved;
} rhino_ruler;

typedef enum rhino_readout_kind : uint16_t { rhino_readout_kind_text, rhino_readout_kind_value, rhino_readout_kind_displacement } rhino_readout_kind;

typedef struct rhino_readout_run {
    rhino_scalar value;
    rhino_scalar unless;
    rhino_range text;
    rhino_range font;
    rhino_range field;
    rhino_scalar refused;
    rhino_scalar accent;
    rhino_scalar size;
    uint32_t format;
    rhino_readout_kind kind;
    uint16_t accelerator;
} rhino_readout_run;

typedef enum rhino_geometry_display : uint32_t {
    rhino_geometry_display_default,
    rhino_geometry_display_faces,
    rhino_geometry_display_edges,
    rhino_geometry_display_boundary,
    rhino_geometry_display_features,
    rhino_geometry_display_silhouette
} rhino_geometry_display;

typedef enum rhino_preview_lighting : uint32_t { rhino_preview_lighting_automatic, rhino_preview_lighting_shaded, rhino_preview_lighting_unlit } rhino_preview_lighting;

typedef enum __attribute__((flag_enum)) rhino_geometry_primitive_flags : uint32_t {
    rhino_geometry_primitive_flags_none = 0U,
    rhino_geometry_primitive_flags_pattern = 1U << 0U
} rhino_geometry_primitive_flags;

typedef struct rhino_geometry_primitive {
    rhino_range texture;
    uint32_t geometry;
    rhino_geometry_display display;
    rhino_preview_lighting lighting;
    float gloss;
    double feature_angle;
    rhino_geometry_primitive_flags flags;
    uint32_t reserved;
} rhino_geometry_primitive;

typedef struct rhino_sector {
    rhino_plane plane;
    rhino_place origin;
    rhino_scalar inner;
    rhino_scalar outer;
    rhino_scalar from;
    rhino_scalar to;
    rhino_arrow_type start_arrow;
    rhino_arrow_type end_arrow;
} rhino_sector;

typedef struct rhino_path {
    rhino_range places;
    rhino_range samples;
    rhino_range spans;
    int32_t degree;
    rhino_arrow_type start_arrow;
    rhino_arrow_type end_arrow;
    rhino_path_flags flags;
} rhino_path;

typedef struct rhino_sweep {
    rhino_interval horizontal;
    rhino_interval vertical;
    int32_t latitudes;
    int32_t longitudes;
    int32_t latitude_highlight;
    int32_t longitude_highlight;
} rhino_sweep;

typedef enum rhino_shape_kind : uint32_t { rhino_shape_kind_box, rhino_shape_kind_plane, rhino_shape_kind_ellipsoid, rhino_shape_kind_cylinder } rhino_shape_kind;

typedef enum __attribute__((flag_enum)) rhino_shape_flags : uint32_t {
    rhino_shape_flags_none = 0U,
    rhino_shape_flags_capped = 1U << 0U,
    rhino_shape_flags_normal_forward = 1U << 1U,
    rhino_shape_flags_normal_backward = 1U << 2U
} rhino_shape_flags;

typedef struct rhino_shape {
    rhino_xform unit;
    rhino_sweep sweep;
    rhino_shape_kind kind;
    rhino_shape_flags flags;
} rhino_shape;

typedef struct rhino_label_place {
    rhino_vector2d offset;
    double cost;
    rhino_text_horizontal_alignment horizontal;
    rhino_text_vertical_alignment vertical;
    uint8_t reserved[6];
} rhino_label_place;

typedef enum __attribute__((flag_enum)) rhino_label_flags : uint32_t { rhino_label_flags_none = 0U, rhino_label_flags_leads = 1U << 0U } rhino_label_flags;

typedef struct rhino_label {
    rhino_place at;
    rhino_range readout;
    rhino_range along;
    rhino_range rail;
    rhino_range places;
    double most;
    int32_t priority;
    rhino_label_flags flags;
} rhino_label;

typedef struct rhino_image {
    rhino_place at;
    rhino_scalar width;
    rhino_scalar height;
    rhino_handle image;
    uint32_t reserved;
} rhino_image;

typedef struct rhino_field {
    rhino_plane plane;
    double left;
    double bottom;
    double right;
    double top;
    const void* program;
    rhino_range scalars;
} rhino_field;

enum : uint32_t { rhino_burst_most_points = 1U << 16U };

typedef struct rhino_burst {
    rhino_place at;
    double span;
    uint32_t seed;
    uint32_t count;
} rhino_burst;

typedef enum rhino_inset_filter : uint32_t { rhino_inset_filter_automatic, rhino_inset_filter_nearest, rhino_inset_filter_linear } rhino_inset_filter;

typedef enum __attribute__((flag_enum)) rhino_inset_flags : uint32_t {
    rhino_inset_flags_none = 0U,
    rhino_inset_flags_associated_alpha = 1U << 0U,
    rhino_inset_flags_annotations = 1U << 1U,
    rhino_inset_flags_selection = 1U << 2U
} rhino_inset_flags;

typedef struct rhino_inset_layer {
    rhino_uuid mode;
    rhino_range objects;
    rhino_range geometry;
    rhino_color ink;
} rhino_inset_layer;

typedef struct rhino_inset {
    rhino_place center;
    rhino_scalar zoom;
    rhino_scalar radius;
    rhino_range places;
    rhino_range edge;
    rhino_scalar minimum;
    rhino_uuid viewport;
    rhino_uuid mode;
    rhino_range objects;
    rhino_range layers;
    rhino_range section;
    rhino_vector2d sample;
    const void* _Nullable texture;
    rhino_handle image;
    uint32_t clip;
    rhino_inset_filter filter;
    rhino_inset_flags flags;
    rhino_range camera_axes;
    rhino_range geometry;
    rhino_range anchor;
} rhino_inset;

typedef enum rhino_primitive_kind : uint32_t {
    rhino_primitive_kind_geometry,
    rhino_primitive_kind_point,
    rhino_primitive_kind_sector,
    rhino_primitive_kind_path,
    rhino_primitive_kind_ruler,
    rhino_primitive_kind_shape,
    rhino_primitive_kind_label,
    rhino_primitive_kind_image,
    rhino_primitive_kind_object,
    rhino_primitive_kind_field,
    rhino_primitive_kind_burst,
    rhino_primitive_kind_inset,
    rhino_primitive_kind_aperture
} rhino_primitive_kind;

typedef union rhino_primitive_data {
    rhino_geometry_primitive geometry;
    rhino_place point;
    rhino_sector sector;
    rhino_path path;
    rhino_ruler ruler;
    rhino_shape shape;
    rhino_label label;
    rhino_image image;
    rhino_uuid object;
    rhino_field field;
    rhino_burst burst;
    rhino_inset inset;
    uint64_t aperture;
} rhino_primitive_data;

typedef struct rhino_primitive {
    rhino_primitive_data data;
    double hatch_pitch;
    double hatch_angle;
    rhino_range fill;
    rhino_primitive_kind kind;
    uint32_t reserved;
} rhino_primitive;

// --- [LISTS]

typedef enum rhino_frame_kind : uint32_t { rhino_frame_kind_model, rhino_frame_kind_sized, rhino_frame_kind_facing } rhino_frame_kind;

typedef enum __attribute__((flag_enum)) rhino_part_flags : uint32_t {
    rhino_part_flags_none = 0U,
    rhino_part_flags_disabled = 1U << 0U,
    rhino_part_flags_menu = 1U << 1U,
    rhino_part_flags_transverse = 1U << 2U,
    rhino_part_flags_output = 1U << 3U
} rhino_part_flags;

typedef struct rhino_part {
    rhino_plane frame;
    rhino_place origin;
    rhino_place repeat_offset;
    rhino_scalar shown;
    rhino_scalar repeat;
    rhino_scalar repeat_rotation;
    rhino_input input;
    rhino_range primitives;
    rhino_range motions;
    rhino_range readout;
    rhino_range tooltip;
    rhino_range step;
    rhino_range scroll;
    rhino_range secondary;
    rhino_range click;
    rhino_uuid viewport;
    uint32_t negative_y;
    uint32_t positive_y;
    uint32_t group;
    uint32_t style;
    uint32_t readout_style;
    uint32_t rank;
    rhino_frame_kind frame_kind;
    rhino_part_flags flags;
    uint64_t id;
} rhino_part;

typedef enum __attribute__((flag_enum)) rhino_presence_flags : uint32_t {
    rhino_presence_flags_none = 0U,
    rhino_presence_flags_hidden = 1U << 0U,
    rhino_presence_flags_disabled = 1U << 1U,
    rhino_presence_flags_follows = 1U << 2U,
    rhino_presence_flags_dark = 1U << 3U,
    rhino_presence_flags_output = 1U << 4U,
    rhino_presence_flags_waits = 1U << 5U,
    rhino_presence_flags_observe = 1U << 6U,
    rhino_presence_flags_keyframed = 1U << 7U
} rhino_presence_flags;

typedef enum rhino_display_pool : uint32_t {
    rhino_display_pool_components,
    rhino_display_pool_landmarks,
    rhino_display_pool_values,
    rhino_display_pool_operations,
    rhino_display_pool_scalars,
    rhino_display_pool_pieces,
    rhino_display_pool_formats,
    rhino_display_pool_graduations,
    rhino_display_pool_stops,
    rhino_display_pool_gradients,
    rhino_display_pool_styles,
    rhino_display_pool_fonts,
    rhino_display_pool_readout_runs,
    rhino_display_pool_label_places,
    rhino_display_pool_rails,
    rhino_display_pool_motions,
    rhino_display_pool_joins,
    rhino_display_pool_snap_curves,
    rhino_display_pool_drags,
    rhino_display_pool_primitives,
    rhino_display_pool_parts,
    rhino_display_pool_objects,
    rhino_display_pool_texts,
    rhino_display_pool_characters,
    rhino_display_pool_geometries,
    rhino_display_pool_inset_layers,
    rhino_display_pool_inset_geometry,
    rhino_display_pool_dashes,
    rhino_display_pool_rail_maps
} rhino_display_pool;

typedef struct rhino_span {
    const void* _Nullable data;
    size_t count;
} rhino_span;

typedef struct rhino_display_list {
    rhino_span pools[rhino_display_pool_rail_maps + 1];
    double scale;
    rhino_range singular;
    rhino_range plural;
    rhino_range frame;
    rhino_presence_flags presence;
    uint32_t alternate;
} rhino_display_list;

typedef struct rhino_refused_row {
    rhino_status status;
    rhino_display_pool pool;
    uint32_t row;
} rhino_refused_row;

typedef enum rhino_value_sample_kind : uint32_t { rhino_value_sample_kind_initial, rhino_value_sample_kind_requested, rhino_value_sample_kind_released } rhino_value_sample_kind;

typedef struct rhino_value_sample {
    uint64_t component;
    double value;
} rhino_value_sample;

typedef struct rhino_value_samples {
    const rhino_value_sample* _Nullable rows;
    uint32_t count;
    rhino_value_sample_kind kind;
} rhino_value_samples;

typedef enum __attribute__((flag_enum)) rhino_display_presentation_flags : uint32_t {
    rhino_display_presentation_flags_none = 0U,
    rhino_display_presentation_flags_attached = 1U << 0U,
    rhino_display_presentation_flags_live = 1U << 1U,
    rhino_display_presentation_flags_staged = 1U << 2U
} rhino_display_presentation_flags;

typedef struct rhino_display_presentation {
    uint64_t definition;
    uint32_t viewport_serial;
    rhino_display_presentation_flags flags;
} rhino_display_presentation;

// --- [EVENTS]

typedef enum rhino_display_event_kind : uint32_t {
    rhino_display_event_kind_moved,
    rhino_display_event_kind_dropped,
    rhino_display_event_kind_ran,
    rhino_display_event_kind_canceled,
    rhino_display_event_kind_transformed,
    rhino_display_event_kind_removed,
    rhino_display_event_kind_detached,
    rhino_display_event_kind_transforming,
    rhino_display_event_kind_grips_deleted,
    rhino_display_event_kind_scrub,
    rhino_display_event_kind_hovered,
    rhino_display_event_kind_adopted,
    rhino_display_event_kind_grip_replacement_finished,
    rhino_display_event_kind_resolving,
    rhino_display_event_kind_acquired,
    rhino_display_event_kind_field_opened,
    rhino_display_event_kind_field_closed,
    rhino_display_event_kind_focused
} rhino_display_event_kind;

typedef struct rhino_grip_replacement {
    uint64_t request;
    uint32_t source_serial;
    uint32_t replacement_serial;
    rhino_object installed;
    rhino_status status;
} rhino_grip_replacement;

typedef enum __attribute__((flag_enum)) rhino_display_pointer_flags : uint32_t {
    rhino_display_pointer_flags_none = 0U,
    rhino_display_pointer_flags_device = 1U << 0U,
    rhino_display_pointer_flags_dpi = 1U << 1U,
    rhino_display_pointer_flags_world = 1U << 2U,
    rhino_display_pointer_flags_ray = 1U << 3U,
    rhino_display_pointer_flags_source = 1U << 4U,
    rhino_display_pointer_flags_snap = 1U << 5U,
    rhino_display_pointer_flags_pressure = 1U << 6U
} rhino_display_pointer_flags;

typedef enum rhino_display_snap_source : uint32_t {
    rhino_display_snap_source_geometry,
    rhino_display_snap_source_added_point,
    rhino_display_snap_source_construction_point,
    rhino_display_snap_source_inference
} rhino_display_snap_source;

typedef struct rhino_display_pointer {
    rhino_uuid viewport;
    rhino_vector2d device;
    double dpi;
    rhino_point world;
    rhino_line ray;
    rhino_vector2d source;
    rhino_point snap;
    double pressure;
    uint32_t viewport_serial;
    uint32_t snap_mode;
    rhino_display_snap_source snap_source;
    rhino_display_pointer_flags flags;
} rhino_display_pointer;

typedef struct rhino_display_contact {
    uint64_t hold;
    uint64_t initiating_part;
    uint64_t editing_part;
    uint64_t captured_definition;
    uint64_t definition;
    rhino_display_pointer origin;
    rhino_display_pointer sampled;
    uint32_t part;
    uint32_t reserved;
} rhino_display_contact;

#ifdef __cplusplus
#define RHINO_EVENT_DEFAULT \
    { \
    }
#else
#define RHINO_EVENT_DEFAULT
#endif

typedef struct rhino_display_event {
    const double* _Nullable values RHINO_EVENT_DEFAULT;
    rhino_text text RHINO_EVENT_DEFAULT;
    void* _Nullable* _Nullable replacement RHINO_EVENT_DEFAULT;
    size_t value_count RHINO_EVENT_DEFAULT;
    rhino_xform xform RHINO_EVENT_DEFAULT;
    rhino_point point RHINO_EVENT_DEFAULT;
    rhino_object object RHINO_EVENT_DEFAULT;
    rhino_component_index component RHINO_EVENT_DEFAULT;
    uint32_t edit RHINO_EVENT_DEFAULT;
    rhino_display_event_kind kind RHINO_EVENT_DEFAULT;
    uint32_t held RHINO_EVENT_DEFAULT;
    const uint32_t* _Nullable parts RHINO_EVENT_DEFAULT;
    size_t part_count RHINO_EVENT_DEFAULT;
    double* _Nullable scrubbed RHINO_EVENT_DEFAULT;
    rhino_uuid viewport RHINO_EVENT_DEFAULT;
    const rhino_grip_replacement* _Nullable grip_replacement RHINO_EVENT_DEFAULT;
    uint64_t definition RHINO_EVENT_DEFAULT;
    const double* _Nullable requested RHINO_EVENT_DEFAULT;
    double* _Nullable resolved RHINO_EVENT_DEFAULT;
    const rhino_display_contact* _Nullable contact RHINO_EVENT_DEFAULT;
} rhino_display_event;

typedef struct rhino_display_callbacks {
    rhino_status (*on)(void* _Nullable context, const rhino_display_event* event);
    void (*_Nullable released)(void* _Nullable context);
    void* _Nullable context;
    rhino_status (*_Nullable paint)(void* _Nullable context, uint64_t definition, uint32_t part, uint32_t primitive, uint32_t fill, void* pipeline);
} rhino_display_callbacks;

#undef RHINO_EVENT_DEFAULT

// --- [APERTURES]

typedef enum __attribute__((flag_enum)) rhino_display_aperture_flags : uint32_t {
    rhino_display_aperture_flags_none = 0U,
    rhino_display_aperture_flags_world = 1U << 0U,
    rhino_display_aperture_flags_depth = 1U << 1U
} rhino_display_aperture_flags;

typedef struct rhino_display_aperture_vertex {
    rhino_vector2d device;
    rhino_vector2d source;
    rhino_point world;
    double depth;
    double reciprocal_w;
} rhino_display_aperture_vertex;

typedef struct rhino_display_aperture {
    uint64_t part_id;
    rhino_range vertices;
    uint32_t part;
    uint32_t primitive;
    rhino_display_aperture_flags flags;
    uint32_t reserved;
} rhino_display_aperture;

#pragma clang diagnostic pop

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rhino_status rhino_display_list_add(
    rhino_session* session, const rhino_display_list* list, rhino_display_callbacks callbacks, rhino_handle* handle, rhino_refused_row* _Nullable refused);

[[gnu::nothrow]] rhino_status rhino_display_list_define(rhino_session* session, rhino_handle handle, const rhino_display_list* list, rhino_refused_row* _Nullable refused);

[[gnu::nothrow]] rhino_status rhino_display_list_values_set(
    rhino_session* session, rhino_handle handle, uint32_t first, const double* _Nullable values, size_t count, rhino_transition transition, const rhino_value_samples* _Nullable sampled);

[[gnu::nothrow]] rhino_status rhino_display_list_bounds_read(rhino_session* session, rhino_handle handle, rhino_bounding_box* bounds);

[[gnu::nothrow]] rhino_status rhino_display_list_view_bounds_read(rhino_session* session, rhino_handle handle, uint32_t document, rhino_uuid viewport, rhino_bounding_box* bounds);

[[gnu::nothrow]] rhino_status rhino_display_list_view_presentation_read(rhino_session* session, rhino_handle handle, uint32_t document, rhino_uuid viewport, rhino_display_presentation* presentation);

[[gnu::nothrow]] rhino_status rhino_display_list_interrupt(rhino_session* session, rhino_handle handle, uint64_t hold);

[[gnu::nothrow]] rhino_status rhino_display_list_apertures_set(rhino_session* session,
    rhino_handle handle,
    uint64_t definition,
    void* pipeline,
    rhino_pipeline_stage_flags stage,
    const rhino_display_aperture* _Nullable rows,
    size_t row_count,
    const rhino_display_aperture_vertex* _Nullable vertices,
    size_t vertex_count);

[[gnu::nothrow]] rhino_status rhino_display_list_draw(rhino_session* session, rhino_handle handle, void* pipeline);

[[gnu::nothrow]] rhino_status rhino_display_list_drag(rhino_session* session, rhino_handle handle, uint32_t document);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
