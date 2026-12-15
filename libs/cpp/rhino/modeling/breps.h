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

// --- [EDGE_CHAINS]

typedef enum rasm_rhino_tangent_direction : uint32_t {
    rasm_rhino_tangent_direction_automatic,
    rasm_rhino_tangent_direction_isocurve,
    rasm_rhino_tangent_direction_perpendicular
} rasm_rhino_tangent_direction;

// --- [EDITS]

typedef enum rasm_rhino_brep_edit_kind : uint32_t {
    rasm_rhino_brep_edit_kind_collapse_edge,
    rasm_rhino_brep_edit_kind_disconnect_edge,
    rasm_rhino_brep_edit_kind_unnest,
    rasm_rhino_brep_edit_kind_combine,
    rasm_rhino_brep_edit_kind_bend_face
} rasm_rhino_brep_edit_kind;

typedef enum rasm_rhino_unnest_curves : uint32_t { rasm_rhino_unnest_curves_edges, rasm_rhino_unnest_curves_trims, rasm_rhino_unnest_curves_both } rasm_rhino_unnest_curves;

typedef enum rasm_rhino_bend_constraint_kind : uint32_t {
    rasm_rhino_bend_constraint_kind_trim_curve,
    rasm_rhino_bend_constraint_kind_trim_surface,
    rasm_rhino_bend_constraint_kind_side_curve,
    rasm_rhino_bend_constraint_kind_side_surface,
    rasm_rhino_bend_constraint_kind_point,
    rasm_rhino_bend_constraint_kind_singular_side,
    rasm_rhino_bend_constraint_kind_closed_side,
    rasm_rhino_bend_constraint_kind_seam
} rasm_rhino_bend_constraint_kind;

// --- [MODELS] --------------------------------------------------------------------------

// --- [EDGE_CHAINS]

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

// --- [EDITS]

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

typedef struct rasm_rhino_brep_combine {
    const int32_t* _Nullable vertex_marks;
    const int32_t* _Nullable edge_marks;
    size_t vertex_count;
    size_t edge_count;
    double tolerance;
} rasm_rhino_brep_combine;

typedef struct rasm_rhino_bend_constraint {
    rasm_rhino_bend_constraint_kind kind;
    int32_t trim_or_side;
    const void* _Nullable geometry;
    rasm_rhino_vector2d uv;
    rasm_rhino_point point;
} rasm_rhino_bend_constraint;

typedef struct rasm_rhino_brep_face_bend {
    const rasm_rhino_bend_constraint* _Nullable constraints;
    size_t constraint_count;
    double tolerance;
    double seconds;
    int32_t face;
    uint32_t reserved;
} rasm_rhino_brep_face_bend;

typedef union rasm_rhino_brep_edit_data {
    rasm_rhino_brep_edge_collapse collapse;
    int32_t edge;
    rasm_rhino_brep_unnest unnest;
    rasm_rhino_brep_combine combine;
    rasm_rhino_brep_face_bend bend;
} rasm_rhino_brep_edit_data;

typedef struct rasm_rhino_brep_edit {
    rasm_rhino_brep_edit_kind kind;
    uint32_t reserved;
    rasm_rhino_brep_edit_data data;
} rasm_rhino_brep_edit;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [EDGE_CHAINS]

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_edge_chain_read(
    const void* brep, const rasm_rhino_edge_link* chain, size_t count, double normalized, rasm_rhino_tangent_direction direction, rasm_rhino_edge_tangents* tangents);

// --- [EDITS]

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_brep_edit_apply(const void* brep, const rasm_rhino_brep_edit* edit, void* _Nullable* _Nonnull result, bool* _Nullable complete);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
