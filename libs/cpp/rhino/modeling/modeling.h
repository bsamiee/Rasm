#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/core/runtime.h"

RASM_RHINO_BEGIN

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum rasm_rhino_fit_kind : uint32_t {
    rasm_rhino_fit_kind_straighten,
    rasm_rhino_fit_kind_linearize,
    rasm_rhino_fit_kind_polyline,
} rasm_rhino_fit_kind;

typedef enum rasm_rhino_surface_crossing_kind : uint32_t {
    rasm_rhino_surface_crossing_kind_transverse,
    rasm_rhino_surface_crossing_kind_tangent,
    rasm_rhino_surface_crossing_kind_overlap,
    rasm_rhino_surface_crossing_kind_transverse_point,
    rasm_rhino_surface_crossing_kind_tangent_point,
    rasm_rhino_surface_crossing_kind_unknown,
} rasm_rhino_surface_crossing_kind;

typedef enum rasm_rhino_multiblend_center_kind : uint32_t {
    rasm_rhino_multiblend_center_kind_automatic,
    rasm_rhino_multiblend_center_kind_center,
    rasm_rhino_multiblend_center_kind_center_and_normal,
} rasm_rhino_multiblend_center_kind;

typedef enum rasm_rhino_bend_constraint_kind : uint32_t {
    rasm_rhino_bend_constraint_kind_trim_curve,
    rasm_rhino_bend_constraint_kind_trim_surface,
    rasm_rhino_bend_constraint_kind_side_curve,
    rasm_rhino_bend_constraint_kind_side_surface,
    rasm_rhino_bend_constraint_kind_point,
    rasm_rhino_bend_constraint_kind_singular_side,
    rasm_rhino_bend_constraint_kind_closed_side,
    rasm_rhino_bend_constraint_kind_seam,
} rasm_rhino_bend_constraint_kind;

typedef enum rasm_rhino_edge_tangent_mode : uint32_t {
    rasm_rhino_edge_tangent_mode_automatic,
    rasm_rhino_edge_tangent_mode_isocurve,
    rasm_rhino_edge_tangent_mode_perpendicular,
} rasm_rhino_edge_tangent_mode;

typedef enum rasm_rhino_subd_edit_kind : uint32_t {
    rasm_rhino_subd_edit_kind_patch,
    rasm_rhino_subd_edit_kind_bridge,
    rasm_rhino_subd_edit_kind_extrude,
    rasm_rhino_subd_edit_kind_expand,
    rasm_rhino_subd_edit_kind_weld,
    rasm_rhino_subd_edit_kind_separate,
    rasm_rhino_subd_edit_kind_merge,
    rasm_rhino_subd_edit_kind_split_edge,
    rasm_rhino_subd_edit_kind_spin_edge,
    rasm_rhino_subd_edit_kind_split_face,
    rasm_rhino_subd_edit_kind_symmetry,
    rasm_rhino_subd_edit_kind_follow_symmetry,
} rasm_rhino_subd_edit_kind;

typedef enum rasm_rhino_subd_symmetry_kind : uint32_t {
    rasm_rhino_subd_symmetry_kind_reflect,
    rasm_rhino_subd_symmetry_kind_rotate,
    rasm_rhino_subd_symmetry_kind_reflect_and_rotate,
} rasm_rhino_subd_symmetry_kind;

typedef enum rasm_rhino_mesh_field : uint32_t {
    rasm_rhino_mesh_field_voronoi,
    rasm_rhino_mesh_field_topology_voronoi,
    rasm_rhino_mesh_field_gaussian,
    rasm_rhino_mesh_field_gaussian_boundary,
    rasm_rhino_mesh_field_dihedral_mean,
    rasm_rhino_mesh_field_dihedral_mean_boundary,
    rasm_rhino_mesh_field_laplacian_mean,
} rasm_rhino_mesh_field;

typedef enum rasm_rhino_brep_topology_kind : uint32_t {
    rasm_rhino_brep_topology_kind_collapse_edge,
    rasm_rhino_brep_topology_kind_disconnect_edge,
    rasm_rhino_brep_topology_kind_unnest,
} rasm_rhino_brep_topology_kind;

typedef enum rasm_rhino_unnest_curves : uint32_t {
    rasm_rhino_unnest_curves_edges,
    rasm_rhino_unnest_curves_trims,
    rasm_rhino_unnest_curves_both,
} rasm_rhino_unnest_curves;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_radius_spline_data {
    double t;
    double distance;
} rasm_rhino_radius_spline_data;

typedef struct rasm_rhino_edge_slide {
    double amount;
    double smoothness;
    bool across;
    bool absolute;
    uint8_t reserved[6];
} rasm_rhino_edge_slide;

typedef struct rasm_rhino_edge_slider_track_result {
    rasm_rhino_point point;
    rasm_rhino_edge_slide slide;
    void* _Nullable geometry;
} rasm_rhino_edge_slider_track_result;

typedef struct rasm_rhino_surface_limits {
    rasm_rhino_interval u;
    rasm_rhino_interval v;
    bool restrict_u;
    bool restrict_v;
    uint8_t reserved[6];
} rasm_rhino_surface_limits;

typedef struct rasm_rhino_surface_intersection {
    double tolerance;
    double overlap;
    double fitting;
    rasm_rhino_surface_limits a;
    rasm_rhino_surface_limits b;
} rasm_rhino_surface_intersection;

typedef struct rasm_rhino_surface_crossing {
    rasm_rhino_point point;
    rasm_rhino_vector2d uv_a;
    rasm_rhino_vector2d uv_b;
    rasm_rhino_surface_crossing_kind kind;
    int32_t curve_index;
} rasm_rhino_surface_crossing;

typedef void (*rasm_rhino_surface_crossings_receive)(void* context, const rasm_rhino_surface_crossing* rows, size_t count);

typedef struct rasm_rhino_multiblend {
    double tolerance;
    int32_t spans;
    int32_t continuity;
    rasm_rhino_multiblend_center_kind kind;
    uint32_t reserved;
    rasm_rhino_point center;
    rasm_rhino_vector normal;
} rasm_rhino_multiblend;

typedef struct rasm_rhino_bend_constraint {
    rasm_rhino_bend_constraint_kind kind;
    int32_t trim_or_side;
    const void* _Nullable geometry;
    rasm_rhino_vector2d uv;
    rasm_rhino_point point;
} rasm_rhino_bend_constraint;

typedef struct rasm_rhino_edge_link {
    int32_t trim;
    bool reversed;
    uint8_t reserved[3];
} rasm_rhino_edge_link;

typedef struct rasm_rhino_edge_tangents {
    rasm_rhino_point point;
    rasm_rhino_vector tangent;
    rasm_rhino_vector binormal;
    rasm_rhino_vector isocurve;
    rasm_rhino_vector surface_tangent;
    rasm_rhino_vector normal;
    rasm_rhino_vector normal_curvature;
    rasm_rhino_vector du;
    rasm_rhino_vector dv;
    rasm_rhino_vector duu;
    rasm_rhino_vector duv;
    rasm_rhino_vector dvv;
    rasm_rhino_vector2d uv;
    int32_t face;
    int32_t edge;
} rasm_rhino_edge_tangents;

typedef struct rasm_rhino_subd_component {
    int32_t type;
    int32_t id;
    bool reversed;
    uint8_t reserved[3];
} rasm_rhino_subd_component;

typedef struct rasm_rhino_subd_patch {
    uint8_t style;
    uint8_t edge_tag;
} rasm_rhino_subd_patch;

typedef struct rasm_rhino_subd_join {
    size_t first_count;
    double weld_location;
    uint8_t edge_tag;
    uint8_t reserved[7];
} rasm_rhino_subd_join;

typedef struct rasm_rhino_subd_extrusion {
    rasm_rhino_xform transform;
    bool boundary_edges;
    bool permit_non_manifold;
    uint8_t reserved[6];
} rasm_rhino_subd_extrusion;

typedef struct rasm_rhino_subd_expansion {
    rasm_rhino_interval offsets;
    rasm_rhino_color face_color;
    uint8_t style;
    bool variable;
    bool has_color;
    uint8_t reserved;
} rasm_rhino_subd_expansion;

typedef struct rasm_rhino_subd_merge {
    double distance;
    double aspect;
    double angle;
    bool boundaries;
    bool crease_edges;
    bool smooth_edges;
    uint8_t reserved[5];
} rasm_rhino_subd_merge;

typedef struct rasm_rhino_subd_face_split {
    uint32_t from;
    uint32_t to;
} rasm_rhino_subd_face_split;

typedef struct rasm_rhino_subd_symmetry {
    rasm_rhino_plane mirror;
    rasm_rhino_line axis;
    rasm_rhino_subd_symmetry_kind kind;
    uint32_t rotations;
    bool world;
    uint8_t reserved[7];
} rasm_rhino_subd_symmetry;

typedef union rasm_rhino_subd_edit_parameters {
    rasm_rhino_subd_patch patch;
    rasm_rhino_subd_join join;
    rasm_rhino_subd_extrusion extrusion;
    rasm_rhino_subd_expansion expansion;
    rasm_rhino_subd_merge merge;
    rasm_rhino_point split_point;
    rasm_rhino_subd_face_split split_face;
    bool clockwise;
    rasm_rhino_subd_symmetry symmetry;
    bool permit_topology_change;
} rasm_rhino_subd_edit_parameters;

typedef struct rasm_rhino_subd_edit {
    rasm_rhino_subd_edit_kind kind;
    uint32_t reserved;
    rasm_rhino_subd_edit_parameters parameters;
    const rasm_rhino_subd_component* _Nullable components;
    size_t count;
} rasm_rhino_subd_edit;

typedef struct rasm_rhino_mesh_location {
    rasm_rhino_point point;
    int32_t face;
    uint32_t reserved;
    double weights[4];
} rasm_rhino_mesh_location;

typedef struct rasm_rhino_mesh_proximity {
    rasm_rhino_mesh_location a;
    rasm_rhino_mesh_location b;
} rasm_rhino_mesh_proximity;

typedef struct rasm_rhino_brep_edge_collapse {
    int32_t edge;
    int32_t vertex;
    bool close_trim_gap;
    uint8_t reserved[3];
} rasm_rhino_brep_edge_collapse;

typedef struct rasm_rhino_brep_unnest {
    rasm_rhino_unnest_curves curves;
    bool extract_single_segments;
    uint8_t reserved[3];
} rasm_rhino_brep_unnest;

typedef union rasm_rhino_brep_topology_shape {
    rasm_rhino_brep_edge_collapse collapse;
    int32_t edge;
    rasm_rhino_brep_unnest unnest;
} rasm_rhino_brep_topology_shape;

typedef struct rasm_rhino_brep_topology_edit {
    rasm_rhino_brep_topology_kind kind;
    rasm_rhino_brep_topology_shape edit;
} rasm_rhino_brep_topology_edit;

// --- [SERVICES] ------------------------------------------------------------------------

typedef struct rasm_rhino_edge_slider rasm_rhino_edge_slider;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CURVES]

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_modeling_curve_offset_normal(
    const void* surface, const void* curve, const rasm_rhino_radius_spline_data* _Nullable heights, size_t count, void* _Nullable* _Nonnull offset);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_modeling_curve_symmetry_read(const void* curve, double tolerance, double angle_tolerance, void* planes);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_modeling_curve_symmetry_set(const void* curve, rasm_rhino_plane plane, double radius, double tolerance, bool rotate, void* _Nullable* _Nonnull result);

// --- [FITTING]

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_modeling_geometry_fit(const void* geometry, rasm_rhino_fit_kind kind, double tolerance, void* _Nullable* _Nonnull fit);

// --- [SURFACES]

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_modeling_multi_blend_create(const void* boundaries, const rasm_rhino_multiblend* options, void* surfaces);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_modeling_surfaces_intersect(
    const void* first, const void* second, const rasm_rhino_surface_intersection* options, void* context, rasm_rhino_surface_crossings_receive receive, void* curves);

// --- [BREPS]

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_modeling_cylindrical_faces_merge(
    const void* brep, int32_t face0, int32_t face1, double tolerance, double angle_tolerance, void* _Nullable* _Nonnull merged);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_modeling_topology_combine(const void* brep,
    const int32_t* _Nullable vertex_marks,
    size_t vertex_count,
    const int32_t* _Nullable edge_marks,
    size_t edge_count,
    double tolerance,
    void* _Nullable* _Nonnull combined,
    bool* _Nullable complete);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_modeling_brep_edit(const void* brep, rasm_rhino_brep_topology_edit edit, void* _Nullable* _Nonnull result);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_modeling_brep_split_disjoint(const void* brep, void* pieces, void* face_origins);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_modeling_brep_face_bend(
    const void* brep, int32_t face, const rasm_rhino_bend_constraint* _Nullable constraints, size_t count, double tolerance, double time_limit, void* _Nullable* _Nonnull result);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_modeling_edge_chain_read(
    const void* brep, const rasm_rhino_edge_link* _Nullable chain, size_t count, double normalized, rasm_rhino_edge_tangent_mode mode, rasm_rhino_edge_tangents* result);

// --- [SUBDS]

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_modeling_subd_edit(void* staged, const rasm_rhino_subd_edit* edit, void* new_components);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_modeling_subd_patches_read(const void* subd, uint8_t size, void* regions, void* surfaces);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_modeling_subd_shown_set(rasm_rhino_object subject, const void* _Nullable geometry);

// --- [MESHES]

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_modeling_mesh_collapse_vertex(const void* mesh, int32_t vertex, int32_t into, void* _Nullable* _Nonnull result);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_modeling_mesh_weld_edges(const void* mesh, const int32_t* _Nullable edges, size_t count, void* _Nullable* _Nonnull result);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_modeling_mesh_join(const void* meshes, const rasm_rhino_color* _Nullable missing_colors, size_t count, void* _Nullable* _Nonnull result);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_modeling_meshes_closest_read(const void* first, const void* second, double limit, bool threaded, rasm_rhino_mesh_proximity* result);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_modeling_mesh_field_read(const void* mesh, rasm_rhino_mesh_field field, void* values, double* total_angle_defect);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_modeling_mesh_field_laplacian(const void* mesh, const double* _Nullable input, size_t count, void* values);

// --- [EDGE_SLIDERS]

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_modeling_edge_slider_create(const void* geometry,
    const int32_t* _Nullable edges,
    size_t edge_count,
    const int32_t* _Nullable vertices,
    size_t vertex_count,
    double minimum_edge_length,
    rasm_rhino_edge_slider* _Nullable* _Nonnull slider);

[[gnu::nothrow]] void rasm_rhino_modeling_edge_slider_destroy(rasm_rhino_edge_slider* _Nullable slider);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_modeling_edge_slider_track(
    rasm_rhino_edge_slider* slider, rasm_rhino_point point, rasm_rhino_edge_slide slide, rasm_rhino_edge_slider_track_result* tracked);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_modeling_edge_slider_slide(rasm_rhino_edge_slider* slider, rasm_rhino_edge_slide slide, void* _Nullable* _Nonnull slid);

RASM_RHINO_END
