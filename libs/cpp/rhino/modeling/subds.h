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
    rasm_rhino_subd_edit_kind_fan_face,
    rasm_rhino_subd_edit_kind_merge_consecutive,
    rasm_rhino_subd_edit_kind_cull_degenerate,
    rasm_rhino_subd_edit_kind_remove_creases,
    rasm_rhino_subd_edit_kind_project_to_plane,
    rasm_rhino_subd_edit_kind_delete_on_plane
} rasm_rhino_subd_edit_kind;

typedef enum rasm_rhino_subd_symmetry_kind : uint32_t {
    rasm_rhino_subd_symmetry_kind_reflect,
    rasm_rhino_subd_symmetry_kind_rotate,
    rasm_rhino_subd_symmetry_kind_reflect_and_rotate
} rasm_rhino_subd_symmetry_kind;

// --- [MODELS] --------------------------------------------------------------------------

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

typedef struct rasm_rhino_subd_symmetry_state {
    rasm_rhino_subd_symmetry symmetry;
    bool holds;
    uint8_t reserved[7];
} rasm_rhino_subd_symmetry_state;

typedef struct rasm_rhino_subd_planar {
    rasm_rhino_plane plane;
    double distance;
} rasm_rhino_subd_planar;

typedef union rasm_rhino_subd_edit_parameters {
    rasm_rhino_subd_patch patch;
    rasm_rhino_subd_join join;
    rasm_rhino_subd_extrusion extrusion;
    rasm_rhino_subd_expansion expansion;
    rasm_rhino_subd_merge merge;
    rasm_rhino_point point;
    rasm_rhino_subd_face_split split_face;
    bool clockwise;
    rasm_rhino_subd_symmetry symmetry;
    bool permit_topology_change;
    rasm_rhino_subd_planar planar;
} rasm_rhino_subd_edit_parameters;

typedef struct rasm_rhino_subd_edit {
    rasm_rhino_subd_edit_kind kind;
    uint32_t reserved;
    rasm_rhino_subd_edit_parameters parameters;
    const rasm_rhino_subd_component* _Nullable components;
    size_t count;
} rasm_rhino_subd_edit;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [EDITS]

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_subd_edit_apply(void* staged, const rasm_rhino_subd_edit* edit, rasm_rhino_rows added);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_subd_preview_set(rasm_rhino_object object, const void* _Nullable staged);

// --- [SYMMETRY]

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_subd_symmetry_read(const void* subd, rasm_rhino_subd_symmetry_state* state);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_subd_symmetry_sets_read(const void* subd, const rasm_rhino_component_index* _Nullable components, size_t count, rasm_rhino_rows sets);

// --- [PATCHES]

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_subd_patches_read(const void* subd, uint8_t size, void* regions, void* surfaces);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
