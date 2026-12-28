#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/buffers.h"
#include "rhino/errors.h"
#include "rhino/geometry.h"
#include "rhino/pixels.h"
#include "rhino/sdk.h"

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
    rhino_mesh_edit_kind_compute_curvature
} rhino_mesh_edit_kind;

typedef enum __attribute__((flag_enum)) rhino_mesh_attribute_flags : uint32_t {
    rhino_mesh_attribute_flags_none = 0U,
    rhino_mesh_attribute_flags_normals = 1U << 0U,
    rhino_mesh_attribute_flags_texture_coordinates = 1U << 1U,
    rhino_mesh_attribute_flags_colors = 1U << 2U,
    rhino_mesh_attribute_flags_curvatures = 1U << 3U
} rhino_mesh_attribute_flags;

typedef struct rhino_mesh_vertex_collapse {
    int32_t vertex;
    int32_t into;
} rhino_mesh_vertex_collapse;

typedef struct rhino_mesh_edge_split {
    const double* _Nullable parameters;
    size_t count;
    int32_t edge;
    uint32_t reserved;
} rhino_mesh_edge_split;

typedef struct rhino_mesh_weld {
    const int32_t* _Nullable edges;
    size_t count;
} rhino_mesh_weld;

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
    rhino_mesh_fill fill;
    bool uses_laplacian;
} rhino_mesh_edit_data;

typedef struct rhino_mesh_edit {
    rhino_mesh_edit_kind kind;
    uint32_t reserved;
    rhino_mesh_edit_data data;
} rhino_mesh_edit;

// --- [BOOLEANS]

typedef enum rhino_mesh_boolean_kind : uint32_t {
    rhino_mesh_boolean_kind_union,
    rhino_mesh_boolean_kind_intersection,
    rhino_mesh_boolean_kind_difference,
    rhino_mesh_boolean_kind_split,
    rhino_mesh_boolean_kind_self_union
} rhino_mesh_boolean_kind;

typedef struct rhino_progress {
    void* _Nullable context;
    void (*_Nullable report)(void* _Nullable context, double fraction);
} rhino_progress;

typedef struct rhino_mesh_boolean {
    const ON_Geometry* _Nonnull const* _Nullable first;
    size_t first_count;
    const ON_Geometry* _Nonnull const* _Nullable second;
    size_t second_count;
    double tolerance;
    double overlap_tolerance;
    rhino_mesh_boolean_kind kind;
    bool completes_open_cuts;
    bool resolves_self_intersections;
    uint8_t reserved[2];
    rhino_cancellation cancellation;
    rhino_progress progress;
} rhino_mesh_boolean;

typedef enum rhino_mesh_boolean_outcome : uint32_t { rhino_mesh_boolean_outcome_declined, rhino_mesh_boolean_outcome_unchanged, rhino_mesh_boolean_outcome_changed } rhino_mesh_boolean_outcome;

typedef struct rhino_mesh_boolean_result {
    const int32_t* _Nullable sources;
    size_t source_count;
    bool open;
    uint8_t reserved[7];
} rhino_mesh_boolean_result;

typedef enum rhino_mesh_boolean_fact_kind : uint32_t {
    rhino_mesh_boolean_fact_kind_open_cut_end,
    rhino_mesh_boolean_fact_kind_unmerged_pair,
    rhino_mesh_boolean_fact_kind_failed_pair
} rhino_mesh_boolean_fact_kind;

typedef struct rhino_mesh_boolean_fact {
    rhino_point point;
    int32_t first;
    int32_t second;
    rhino_mesh_boolean_fact_kind kind;
    uint32_t reserved;
} rhino_mesh_boolean_fact;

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

// --- [PROXIMITY]

typedef struct rhino_mesh_location {
    rhino_point point;
    int32_t face;
    uint32_t reserved;
    double weights[4];
} rhino_mesh_location;

typedef struct rhino_mesh_proximity {
    rhino_mesh_location a;
    rhino_mesh_location b;
} rhino_mesh_proximity;

// --- [EDGE_SLIDING]

typedef struct rhino_edge_slider rhino_edge_slider;

typedef struct rhino_edge_slide {
    double amount;
    double smoothness;
    bool across;
    bool absolute;
    uint8_t reserved[6];
} rhino_edge_slide;

typedef struct rhino_edge_slide_result {
    rhino_point point;
    double amount;
    ON_Geometry* _Nullable geometry;
} rhino_edge_slide_result;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rhino_status rhino_mesh_edit_apply(const ON_Geometry* mesh, const rhino_mesh_edit* edit, ON_Geometry* _Nullable* _Nonnull result);

[[gnu::nothrow]] rhino_status rhino_meshes_join(
    const ON_Geometry* _Nonnull const* _Nullable meshes, size_t count, const rhino_color* _Nullable missing_colors, size_t color_count, ON_Geometry* _Nullable* _Nonnull result);

[[gnu::nothrow]] rhino_status rhino_mesh_boolean_create(const rhino_mesh_boolean* boolean, rhino_mesh_boolean_outcome* outcome, rhino_rows meshes, rhino_rows facts, rhino_rows log);

[[gnu::nothrow]] rhino_status rhino_mesh_field_read(const ON_Geometry* mesh, rhino_mesh_field field, rhino_rows samples);

[[gnu::nothrow]] rhino_status rhino_mesh_laplacian_read(const ON_Geometry* mesh, const double* _Nullable input, size_t count, rhino_rows samples);

[[gnu::nothrow]] rhino_status rhino_meshes_closest_points_read(const ON_Geometry* first, const ON_Geometry* second, double limit, bool threaded, rhino_mesh_proximity* pair);

[[gnu::nothrow]] rhino_status rhino_search_tree_build(const ON_Geometry* geometry, rhino_cancellation cancellation);

[[gnu::nothrow]] rhino_status rhino_edge_slider_create(const ON_Geometry* geometry,
    const int32_t* _Nullable edges,
    size_t edge_count,
    const int32_t* _Nullable vertices,
    size_t vertex_count,
    double minimum_edge_length,
    rhino_edge_slider* _Nullable* _Nonnull slider);

[[gnu::nothrow]] void rhino_edge_slider_destroy(rhino_edge_slider* _Nullable slider);

[[gnu::nothrow]] rhino_status rhino_edge_slider_slide(rhino_edge_slider* slider, rhino_edge_slide slide, const rhino_point* _Nullable toward, rhino_edge_slide_result* result);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
