#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/values/buffers.h"
#include "rhino/values/errors.h"
#include "rhino/values/geometry.h"
#include "rhino/values/identities.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

// --- [EDITS]

typedef enum rhino_curve_edit_kind : uint32_t { rhino_curve_edit_kind_offset_normal, rhino_curve_edit_kind_symmetrize } rhino_curve_edit_kind;

// --- [OVERLAPS]

typedef enum rhino_overlap_mode : uint32_t { rhino_overlap_mode_whole_curves, rhino_overlap_mode_segments, rhino_overlap_mode_partial } rhino_overlap_mode;

// --- [MODELS] --------------------------------------------------------------------------

// --- [EDITS]

typedef struct rhino_height {
    double parameter;
    double distance;
} rhino_height;

typedef struct rhino_curve_offset {
    const void* surface;
    const rhino_height* _Nullable heights;
    size_t height_count;
    double tolerance;
} rhino_curve_offset;

typedef struct rhino_curve_symmetrize {
    rhino_plane plane;
    double radius;
    double tolerance;
    bool rotate;
    uint8_t reserved[7];
} rhino_curve_symmetrize;

typedef union rhino_curve_edit_data {
    rhino_curve_offset offset;
    rhino_curve_symmetrize symmetrize;
} rhino_curve_edit_data;

typedef struct rhino_curve_edit {
    rhino_curve_edit_kind kind;
    uint32_t reserved;
    rhino_curve_edit_data data;
} rhino_curve_edit;

// --- [OVERLAPS]

typedef struct rhino_overlap {
    rhino_plane plane;
    double tolerance;
    const void* _Nullable locked;
    rhino_overlap_mode mode;
    bool locked_alone;
    uint8_t reserved[3];
    rhino_cancellation cancellation;
} rhino_overlap;

typedef struct rhino_overlap_fate {
    const rhino_component_index* _Nullable segments;
    size_t segment_count;
    void* _Nullable replacement;
    int32_t object;
    bool entire;
    uint8_t reserved[3];
} rhino_overlap_fate;

// --- [SURFACE_CURVES]

typedef struct rhino_surface_node {
    rhino_vector2d uv;
    double parameter;
    bool fixed;
    uint8_t reserved[7];
} rhino_surface_node;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [EDITS]

[[gnu::nothrow]] rhino_status rhino_curve_edit_apply(const void* curve, const rhino_curve_edit* edit, void* _Nullable* _Nonnull result);

[[gnu::nothrow]] rhino_status rhino_curve_offset_normal(
    const void* curve, const rhino_curve_offset* offset, uint32_t max_refinements, rhino_cancellation cancellation, void* _Nullable* _Nonnull result);

[[gnu::nothrow]] rhino_status rhino_curve_symmetry_read(const void* curve, double tolerance, double angle_tolerance, rhino_rows planes);

// --- [OVERLAPS]

[[gnu::nothrow]] rhino_status rhino_overlaps_read(const void* geometries, const rhino_overlap* options, rhino_rows fates);

// --- [SURFACE_CURVES]

[[gnu::nothrow]] rhino_status rhino_surface_curve_solve(
    const void* surface, const rhino_surface_node* nodes, size_t count, const double* _Nullable tolerances, int32_t levels, bool periodic, rhino_rows solved);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
