#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/values/buffers.h"
#include "rhino/values/errors.h"
#include "rhino/values/geometry.h"
#include "rhino/values/identities.h"
#include "rhino/values/pixels.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum rhino_subd_edit_kind : uint32_t {
    rhino_subd_edit_kind_patch,
    rhino_subd_edit_kind_extrude,
    rhino_subd_edit_kind_expand,
    rhino_subd_edit_kind_weld,
    rhino_subd_edit_kind_separate,
    rhino_subd_edit_kind_merge,
    rhino_subd_edit_kind_split_edge,
    rhino_subd_edit_kind_spin_edge,
    rhino_subd_edit_kind_split_face,
    rhino_subd_edit_kind_symmetry,
    rhino_subd_edit_kind_follow_symmetry,
    rhino_subd_edit_kind_fan_face,
    rhino_subd_edit_kind_merge_consecutive,
    rhino_subd_edit_kind_cull_degenerate,
    rhino_subd_edit_kind_remove_creases,
    rhino_subd_edit_kind_project_to_plane,
    rhino_subd_edit_kind_delete_on_plane,
    rhino_subd_edit_kind_bridge
} rhino_subd_edit_kind;

typedef enum rhino_subd_symmetry_kind : uint32_t { rhino_subd_symmetry_kind_reflect, rhino_subd_symmetry_kind_rotate, rhino_subd_symmetry_kind_reflect_and_rotate } rhino_subd_symmetry_kind;

typedef enum rhino_subd_correspondence_kind : uint32_t {
    rhino_subd_correspondence_kind_exact,
    rhino_subd_correspondence_kind_partial,
    rhino_subd_correspondence_kind_unknown
} rhino_subd_correspondence_kind;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rhino_subd_component {
    int32_t type;
    int32_t id;
    bool reversed;
    uint8_t reserved[3];
} rhino_subd_component;

typedef struct rhino_subd_patch {
    uint8_t style;
    uint8_t edge_tag;
} rhino_subd_patch;

typedef struct rhino_subd_join {
    size_t first_count;
    double weld_location;
    uint8_t edge_tag;
    uint8_t reserved[7];
} rhino_subd_join;

typedef struct rhino_subd_bridge {
    size_t first_count;
    uint8_t edge_tag;
    uint8_t reserved[7];
} rhino_subd_bridge;

typedef struct rhino_subd_extrusion {
    rhino_xform transform;
    bool boundary_edges;
    bool permit_non_manifold;
    uint8_t reserved[6];
} rhino_subd_extrusion;

typedef struct rhino_subd_expansion {
    rhino_interval offsets;
    rhino_color face_color;
    uint8_t style;
    bool variable;
    bool has_color;
    uint8_t reserved;
} rhino_subd_expansion;

typedef struct rhino_subd_merge {
    double distance;
    double aspect;
    double angle;
    bool boundaries;
    bool crease_edges;
    bool smooth_edges;
    uint8_t reserved[5];
} rhino_subd_merge;

typedef struct rhino_subd_face_split {
    uint32_t from;
    uint32_t to;
} rhino_subd_face_split;

typedef struct rhino_subd_symmetry {
    rhino_plane mirror;
    rhino_line axis;
    rhino_subd_symmetry_kind kind;
    uint32_t rotations;
    bool world;
    uint8_t reserved[7];
} rhino_subd_symmetry;

typedef struct rhino_subd_symmetry_state {
    rhino_subd_symmetry symmetry;
    bool holds;
    uint8_t reserved[7];
} rhino_subd_symmetry_state;

typedef struct rhino_subd_planar {
    rhino_plane plane;
    double distance;
} rhino_subd_planar;

typedef union rhino_subd_edit_parameters {
    rhino_subd_patch patch;
    rhino_subd_join join;
    rhino_subd_extrusion extrusion;
    rhino_subd_expansion expansion;
    rhino_subd_merge merge;
    rhino_point point;
    rhino_subd_face_split split_face;
    bool clockwise;
    rhino_subd_symmetry symmetry;
    bool permit_topology_change;
    rhino_subd_planar planar;
    rhino_subd_bridge bridge;
} rhino_subd_edit_parameters;

typedef struct rhino_subd_edit {
    rhino_subd_edit_kind kind;
    uint32_t reserved;
    rhino_subd_edit_parameters parameters;
    const rhino_subd_component* _Nullable components;
    size_t count;
} rhino_subd_edit;

typedef struct rhino_subd_change {
    rhino_component_index source;
    rhino_component_index target;
    bool added;
    bool paired;
    uint8_t reserved[6];
} rhino_subd_change;

typedef struct rhino_subd_edit_report {
    rhino_subd_correspondence_kind correspondence;
    uint32_t affected;
    bool has_affected_count;
    uint8_t reserved[7];
} rhino_subd_edit_report;

typedef struct rhino_subd_region {
    const uint16_t* _Nullable subdivisions;
    uint32_t component;
    uint16_t depth;
    uint16_t subdivision_count;
    bool reversed;
    bool transient;
    uint8_t reserved[6];
} rhino_subd_region;

typedef struct rhino_subd_patch_region {
    rhino_subd_region face;
    rhino_subd_region edges[4];
    uint32_t vertices[4];
} rhino_subd_patch_region;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [EDITS]

[[gnu::nothrow]] rhino_status rhino_subd_edit_apply(void* staged, const rhino_subd_edit* edit, rhino_rows added);

[[gnu::nothrow]] rhino_status rhino_subd_edit_apply_tracked(void* staged, const rhino_subd_edit* edit, rhino_rows changes, rhino_subd_correspondence_kind* _Nullable correspondence);

[[gnu::nothrow]] rhino_status rhino_subd_edit_create(
    const void* subd, const rhino_subd_edit* edit, const rhino_rows* _Nullable changes, rhino_subd_edit_report* _Nullable report, void* _Nullable* _Nonnull result);

[[gnu::nothrow]] rhino_status rhino_subd_preview_set(rhino_object object, const void* _Nullable staged);

// --- [SYMMETRY]

[[gnu::nothrow]] rhino_status rhino_subd_symmetry_read(const void* subd, rhino_subd_symmetry_state* state);

[[gnu::nothrow]] rhino_status rhino_subd_symmetry_sets_read(const void* subd, const rhino_component_index* _Nullable components, size_t count, rhino_rows sets);

// --- [PATCHES]

[[gnu::nothrow]] rhino_status rhino_subd_patches_read(const void* subd, uint8_t size, void* regions, void* surfaces);

[[gnu::nothrow]] rhino_status rhino_subd_patches_read_owned(const void* subd, uint8_t size, rhino_owned_rows patches);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
