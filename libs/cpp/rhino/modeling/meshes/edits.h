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

typedef enum rasm_rhino_mesh_edit_kind : uint32_t {
    rasm_rhino_mesh_edit_kind_collapse_vertex,
    rasm_rhino_mesh_edit_kind_collapse_face,
    rasm_rhino_mesh_edit_kind_split_edge,
    rasm_rhino_mesh_edit_kind_weld_edges,
    rasm_rhino_mesh_edit_kind_fill_attributes,
    rasm_rhino_mesh_edit_kind_compute_curvature
} rasm_rhino_mesh_edit_kind;

typedef enum __attribute__((flag_enum)) rasm_rhino_mesh_attribute_flags : uint32_t {
    rasm_rhino_mesh_attribute_flags_none = 0U,
    rasm_rhino_mesh_attribute_flags_normals = 1U << 0U,
    rasm_rhino_mesh_attribute_flags_texture_coordinates = 1U << 1U,
    rasm_rhino_mesh_attribute_flags_colors = 1U << 2U,
    rasm_rhino_mesh_attribute_flags_curvatures = 1U << 3U
} rasm_rhino_mesh_attribute_flags;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_mesh_vertex_collapse {
    int32_t vertex;
    int32_t into;
} rasm_rhino_mesh_vertex_collapse;

typedef struct rasm_rhino_mesh_edge_split {
    const double* parameters;
    size_t count;
    int32_t edge;
    uint32_t reserved;
} rasm_rhino_mesh_edge_split;

typedef struct rasm_rhino_mesh_weld {
    const int32_t* edges;
    size_t count;
} rasm_rhino_mesh_weld;

typedef struct rasm_rhino_mesh_fill {
    rasm_rhino_mesh_attribute_flags attributes;
    int32_t cached_texture_coordinates;
    rasm_rhino_color color;
} rasm_rhino_mesh_fill;

typedef union rasm_rhino_mesh_edit_data {
    rasm_rhino_mesh_vertex_collapse vertex;
    int32_t face;
    rasm_rhino_mesh_edge_split split;
    rasm_rhino_mesh_weld weld;
    rasm_rhino_mesh_fill fill;
    bool uses_laplacian;
} rasm_rhino_mesh_edit_data;

typedef struct rasm_rhino_mesh_edit {
    rasm_rhino_mesh_edit_kind kind;
    uint32_t reserved;
    rasm_rhino_mesh_edit_data data;
} rasm_rhino_mesh_edit;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_mesh_edit_apply(const void* mesh, const rasm_rhino_mesh_edit* edit, void* _Nullable* _Nonnull result);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
