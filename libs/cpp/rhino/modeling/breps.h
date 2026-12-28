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

typedef struct rhino_edge_chain_refusal {
    int32_t link;
    int32_t sample;
} rhino_edge_chain_refusal;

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

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rhino_status rhino_edge_chain_evaluate(const ON_Geometry* brep,
    const rhino_edge_chain_link* _Nullable chain,
    size_t link_count,
    rhino_tangent_direction direction,
    const double* _Nullable parameters,
    size_t sample_count,
    rhino_rows samples,
    rhino_edge_chain_refusal* refusal);

[[gnu::nothrow]] rhino_status rhino_brep_edit_apply(const ON_Geometry* brep, const rhino_brep_edit* edit, ON_Geometry* _Nullable* _Nonnull result, bool* _Nullable complete);

[[gnu::nothrow]] rhino_status rhino_brep_face_bend(const ON_Geometry* brep, const rhino_face_bend* bend, ON_Geometry* _Nullable* _Nonnull surface, int32_t* refused);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
