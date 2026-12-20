#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/values/buffers.h"
#include "rhino/values/errors.h"
#include "rhino/values/geometry.h"
#include "rhino/values/pixels.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

// --- [EDITS]

typedef enum rhino_mesh_edit_kind : uint32_t {
    rhino_mesh_edit_kind_collapse_vertex,
    rhino_mesh_edit_kind_collapse_face,
    rhino_mesh_edit_kind_split_edge,
    rhino_mesh_edit_kind_weld_edges,
    rhino_mesh_edit_kind_fill_attributes,
    rhino_mesh_edit_kind_compute_curvature,
    rhino_mesh_edit_kind_unweld_vertices
} rhino_mesh_edit_kind;

typedef enum __attribute__((flag_enum)) rhino_mesh_attribute_flags : uint32_t {
    rhino_mesh_attribute_flags_none = 0U,
    rhino_mesh_attribute_flags_normals = 1U << 0U,
    rhino_mesh_attribute_flags_texture_coordinates = 1U << 1U,
    rhino_mesh_attribute_flags_colors = 1U << 2U,
    rhino_mesh_attribute_flags_curvatures = 1U << 3U
} rhino_mesh_attribute_flags;

// --- [JOINS]

typedef enum rhino_mesh_boolean_kind : uint32_t {
    rhino_mesh_boolean_kind_union,
    rhino_mesh_boolean_kind_intersection,
    rhino_mesh_boolean_kind_difference,
    rhino_mesh_boolean_kind_split,
    rhino_mesh_boolean_kind_self_union
} rhino_mesh_boolean_kind;

typedef enum rhino_mesh_boolean_outcome : uint32_t { rhino_mesh_boolean_outcome_declined, rhino_mesh_boolean_outcome_unchanged, rhino_mesh_boolean_outcome_changed } rhino_mesh_boolean_outcome;

typedef enum rhino_mesh_boolean_fact_kind : uint32_t {
    rhino_mesh_boolean_fact_kind_open_cut_end,
    rhino_mesh_boolean_fact_kind_unmerged_pair,
    rhino_mesh_boolean_fact_kind_open_result,
    rhino_mesh_boolean_fact_kind_failed_pair,
    rhino_mesh_boolean_fact_kind_unchanged,
    rhino_mesh_boolean_fact_kind_contributor,
    rhino_mesh_boolean_fact_kind_declined
} rhino_mesh_boolean_fact_kind;

// --- [FIELDS]

typedef enum rhino_mesh_field : uint32_t {
    rhino_mesh_field_voronoi,
    rhino_mesh_field_topology_voronoi,
    rhino_mesh_field_gaussian,
    rhino_mesh_field_gaussian_boundary,
    rhino_mesh_field_dihedral_mean,
    rhino_mesh_field_dihedral_mean_boundary,
    rhino_mesh_field_laplacian_mean
} rhino_mesh_field;

// --- [MODELS] --------------------------------------------------------------------------

// --- [EDITS]

typedef struct rhino_mesh_vertex_collapse {
    int32_t vertex;
    int32_t into;
} rhino_mesh_vertex_collapse;

typedef struct rhino_mesh_edge_split {
    const double* parameters;
    size_t count;
    int32_t edge;
    uint32_t reserved;
} rhino_mesh_edge_split;

typedef struct rhino_mesh_weld {
    const int32_t* edges;
    size_t count;
} rhino_mesh_weld;

typedef struct rhino_mesh_vertex_unweld {
    const int32_t* _Nullable vertices;
    size_t count;
    bool modifies_normals;
    uint8_t reserved[7];
} rhino_mesh_vertex_unweld;

typedef struct rhino_mesh_fill {
    rhino_mesh_attribute_flags attributes;
    int32_t cached_texture_coordinates;
    rhino_color color;
} rhino_mesh_fill;

typedef union rhino_mesh_edit_data {
    rhino_mesh_vertex_collapse vertex;
    int32_t face;
    rhino_mesh_edge_split split;
    rhino_mesh_weld weld;
    rhino_mesh_vertex_unweld unweld;
    rhino_mesh_fill fill;
    bool uses_laplacian;
} rhino_mesh_edit_data;

typedef struct rhino_mesh_edit {
    rhino_mesh_edit_kind kind;
    uint32_t reserved;
    rhino_mesh_edit_data data;
} rhino_mesh_edit;

// --- [JOINS]

typedef struct rhino_mesh_boolean {
    rhino_mesh_boolean_kind kind;
    bool completes_open_cuts;
    bool resolves_self_intersections;
    uint8_t reserved[2];
    double tolerance;
    double overlap_tolerance;
    rhino_cancellation cancellation;
} rhino_mesh_boolean;

typedef struct rhino_mesh_boolean_fact {
    rhino_point point;
    int32_t first;
    int32_t second;
    rhino_mesh_boolean_fact_kind kind;
    uint32_t reserved;
} rhino_mesh_boolean_fact;

typedef struct rhino_mesh_boolean_observer {
    void* _Nullable context;
    void (*_Nullable progress)(void* _Nullable context, double fraction);
    const rhino_rows* _Nullable log;
} rhino_mesh_boolean_observer;

// --- [FIELDS]

typedef struct rhino_mesh_topology {
    int32_t topology_vertices;
    int32_t topology_edges;
    int32_t faces;
    int32_t naked_edges;
    int32_t non_manifold_edges;
    int32_t non_manifold_vertices;
    int32_t isolated_vertices;
    int32_t components;
    int32_t euler_characteristic;
    int32_t invalid_samples;
    double total_angle_defect;
    bool has_total_angle_defect;
    uint8_t reserved[7];
} rhino_mesh_topology;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [EDITS]

[[gnu::nothrow]] rhino_status rhino_mesh_edit_apply(const void* mesh, const rhino_mesh_edit* edit, void* _Nullable* _Nonnull result);

// --- [JOINS]

[[gnu::nothrow]] rhino_status rhino_mesh_join_create(const void* meshes, const rhino_color* _Nullable missing_colors, size_t count, void* _Nullable* _Nonnull result);

[[gnu::nothrow]] rhino_status rhino_mesh_boolean_create(const void* first, const void* _Nullable second, const rhino_mesh_boolean* boolean, void* meshes, rhino_rows facts);

[[gnu::nothrow]] rhino_status rhino_mesh_boolean_create_reported(const void* first,
    const void* _Nullable second,
    const rhino_mesh_boolean* boolean,
    void* meshes,
    const rhino_rows* _Nullable facts,
    const rhino_mesh_boolean_observer* _Nullable observer,
    rhino_mesh_boolean_outcome* outcome);

// --- [FIELDS]

[[gnu::nothrow]] rhino_status rhino_mesh_field_read(const void* mesh, rhino_mesh_field field, void* vertex_values, double* total_angle_defect);

[[gnu::nothrow]] rhino_status rhino_mesh_field_read_diagnosed(const void* mesh, rhino_mesh_field field, void* vertex_values, rhino_mesh_topology* topology);

[[gnu::nothrow]] rhino_status rhino_mesh_laplacian_read(const void* mesh, const double* input, size_t count, void* vertex_values);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
