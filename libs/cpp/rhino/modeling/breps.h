#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/buffers.h"
#include "rhino/errors.h"
#include "rhino/geometry.h"
#include "rhino/sdk.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

// --- [EDGE_CHAINS]

typedef enum rhino_tangent_direction : uint32_t { rhino_tangent_direction_automatic, rhino_tangent_direction_isocurve, rhino_tangent_direction_perpendicular } rhino_tangent_direction;

typedef struct rhino_edge_chain_link {
    int32_t trim;
    bool reversed;
    uint8_t reserved[3];
} rhino_edge_chain_link;

typedef struct rhino_edge_chain_sample {
    rhino_point point;
    rhino_vector tangent;
    rhino_vector binormal;
    rhino_vector isocurve;
    rhino_vector surface_tangent;
    rhino_vector normal;
    rhino_vector normal_curvature;
    rhino_vector du;
    rhino_vector dv;
    rhino_vector duu;
    rhino_vector duv;
    rhino_vector dvv;
    rhino_vector2d uv;
    int32_t face;
    int32_t edge;
} rhino_edge_chain_sample;

// --- [EDITS]

typedef enum rhino_brep_edit_kind : uint32_t {
    rhino_brep_edit_kind_collapse_edge,
    rhino_brep_edit_kind_disconnect_edge,
    rhino_brep_edit_kind_unnest,
    rhino_brep_edit_kind_combine
} rhino_brep_edit_kind;

typedef struct rhino_brep_edge_collapse {
    int32_t edge;
    int32_t vertex;
    bool close_trim_gap;
    uint8_t reserved[3];
} rhino_brep_edge_collapse;

typedef enum rhino_unnest_curves : uint32_t { rhino_unnest_curves_edges, rhino_unnest_curves_trims, rhino_unnest_curves_both } rhino_unnest_curves;

typedef struct rhino_brep_unnest {
    rhino_unnest_curves curves;
    bool extract_single_segments;
    uint8_t reserved[3];
} rhino_brep_unnest;

typedef struct rhino_brep_combine {
    const int32_t* _Nullable vertex_marks;
    const int32_t* _Nullable edge_marks;
    size_t vertex_count;
    size_t edge_count;
    double tolerance;
} rhino_brep_combine;

typedef union rhino_brep_edit_data {
    rhino_brep_edge_collapse collapse;
    int32_t edge;
    rhino_brep_unnest unnest;
    rhino_brep_combine combine;
} rhino_brep_edit_data;

typedef struct rhino_brep_edit {
    rhino_brep_edit_kind kind;
    uint32_t reserved;
    rhino_brep_edit_data data;
} rhino_brep_edit;

// --- [BENDS]

typedef enum rhino_bend_constraint_kind : uint32_t {
    rhino_bend_constraint_kind_trim_curve,
    rhino_bend_constraint_kind_trim_surface,
    rhino_bend_constraint_kind_side_curve,
    rhino_bend_constraint_kind_side_surface,
    rhino_bend_constraint_kind_point,
    rhino_bend_constraint_kind_singular_side,
    rhino_bend_constraint_kind_closed_side,
    rhino_bend_constraint_kind_seam
} rhino_bend_constraint_kind;

typedef struct rhino_bend_constraint {
    rhino_bend_constraint_kind kind;
    int32_t trim_or_side;
    const ON_Geometry* _Nullable geometry;
    rhino_vector2d uv;
    rhino_point point;
} rhino_bend_constraint;

typedef struct rhino_face_bend {
    const rhino_bend_constraint* _Nullable constraints;
    size_t constraint_count;
    double tolerance;
    double seconds;
    rhino_cancellation cancellation;
    int32_t face;
    uint32_t reserved;
} rhino_face_bend;

// --- [CONSTRUCTION]

typedef enum rhino_loft_kind : uint32_t { rhino_loft_kind_normal, rhino_loft_kind_loose, rhino_loft_kind_tight, rhino_loft_kind_straight, rhino_loft_kind_uniform } rhino_loft_kind;

typedef enum rhino_loft_condition : uint32_t {
    rhino_loft_condition_tight,
    rhino_loft_condition_straight,
    rhino_loft_condition_loose,
    rhino_loft_condition_natural,
    rhino_loft_condition_tangent
} rhino_loft_condition;

typedef struct rhino_loft_end {
    rhino_point point;
    rhino_loft_condition condition;
    rhino_tangent_direction direction;
    bool has_point;
    bool matches_tangent;
    uint8_t reserved[6];
} rhino_loft_end;

typedef struct rhino_loft_section {
    const ON_Geometry* curve;
    const ON_Geometry* _Nullable brep;
    rhino_plane plane;
    double seam;
    int32_t trim;
    bool reversed;
    bool planar;
    uint8_t reserved[2];
} rhino_loft_section;

typedef enum rhino_loft_simplification : uint32_t { rhino_loft_simplification_none, rhino_loft_simplification_rebuild, rhino_loft_simplification_refit } rhino_loft_simplification;

typedef struct rhino_loft {
    rhino_loft_end start;
    rhino_loft_end end;
    double tolerance;
    double angle_tolerance_radians;
    double refit_tolerance;
    int32_t rebuild_points;
    rhino_loft_kind kind;
    rhino_loft_simplification simplification;
    bool closed;
    bool solid;
    bool splits_at_tangents;
    uint8_t reserved;
} rhino_loft;

typedef enum rhino_multi_blend_center_kind : uint32_t {
    rhino_multi_blend_center_kind_automatic,
    rhino_multi_blend_center_kind_center,
    rhino_multi_blend_center_kind_center_and_normal,
    rhino_multi_blend_center_kind_refined
} rhino_multi_blend_center_kind;

typedef struct rhino_multi_blend {
    double tolerance;
    double angle_tolerance_radians;
    int32_t spans;
    int32_t continuity;
    rhino_multi_blend_center_kind kind;
    int32_t max_refinements;
    rhino_point center;
    rhino_vector normal;
    double curvature_relative_tolerance;
    double curvature_zero_tolerance;
} rhino_multi_blend;

typedef enum rhino_fit_kind : uint32_t { rhino_fit_kind_straighten, rhino_fit_kind_linearize, rhino_fit_kind_polyline } rhino_fit_kind;

typedef struct rhino_unroll_result {
    int32_t face_index;
    int32_t source_index;
} rhino_unroll_result;

// --- [CROSSINGS]

typedef struct rhino_surface_limits {
    rhino_interval u;
    rhino_interval v;
} rhino_surface_limits;

typedef struct rhino_surface_intersection {
    double tolerance;
    double overlap_tolerance;
    double fitting_tolerance;
    rhino_surface_limits a;
    rhino_surface_limits b;
} rhino_surface_intersection;

typedef enum rhino_surface_crossing_kind : uint32_t {
    rhino_surface_crossing_kind_unknown,
    rhino_surface_crossing_kind_transverse,
    rhino_surface_crossing_kind_tangent,
    rhino_surface_crossing_kind_overlap,
    rhino_surface_crossing_kind_transverse_point,
    rhino_surface_crossing_kind_tangent_point
} rhino_surface_crossing_kind;

typedef struct rhino_surface_crossing {
    rhino_point point;
    rhino_vector2d uv_a;
    rhino_vector2d uv_b;
    rhino_surface_crossing_kind kind;
    int32_t curve_3d;
    int32_t curve_a;
    int32_t curve_b;
} rhino_surface_crossing;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rhino_status rhino_edge_chain_evaluate(const ON_Geometry* brep,
    const rhino_edge_chain_link* _Nullable chain,
    size_t link_count,
    rhino_tangent_direction direction,
    const double* _Nullable parameters,
    size_t sample_count,
    rhino_rows samples,
    int32_t* refused);

[[gnu::nothrow]] rhino_status rhino_brep_edit_apply(const ON_Geometry* brep, const rhino_brep_edit* edit, ON_Geometry* _Nullable* _Nonnull result, bool* _Nullable complete);

[[gnu::nothrow]] rhino_status rhino_brep_face_bend(const ON_Geometry* brep, const rhino_face_bend* bend, ON_Geometry* _Nullable* _Nonnull surface, int32_t* refused);

[[gnu::nothrow]] rhino_status rhino_loft_create(const rhino_loft* loft, const rhino_loft_section* _Nullable sections, size_t count, rhino_rows breps, int32_t* refused);

[[gnu::nothrow]] rhino_status rhino_multi_blend_create(const ON_Geometry* _Nonnull const* _Nullable boundaries, size_t count, const rhino_multi_blend* blend, rhino_rows surfaces);

[[gnu::nothrow]] rhino_status rhino_fit_create(const ON_Geometry* geometry, rhino_fit_kind kind, double tolerance, ON_Geometry* _Nullable* _Nonnull fit);

[[gnu::nothrow]] rhino_status rhino_unroll_create(
    const ON_Geometry* source, const ON_Geometry* _Nonnull const* _Nullable marks, size_t mark_count, double absolute_tolerance, double relative_tolerance, rhino_rows results, int32_t* refused);

[[gnu::nothrow]] rhino_status rhino_surface_crossings_read(const ON_Geometry* first, const ON_Geometry* second, const rhino_surface_intersection* options, rhino_rows crossings, rhino_rows curves);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
