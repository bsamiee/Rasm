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

// --- [EDITS]

typedef enum rasm_rhino_curve_edit_kind : uint32_t { rasm_rhino_curve_edit_kind_offset_normal, rasm_rhino_curve_edit_kind_symmetrize } rasm_rhino_curve_edit_kind;

// --- [OVERLAPS]

typedef enum rasm_rhino_overlap_mode : uint32_t { rasm_rhino_overlap_mode_whole_curves, rasm_rhino_overlap_mode_segments, rasm_rhino_overlap_mode_partial } rasm_rhino_overlap_mode;

// --- [MODELS] --------------------------------------------------------------------------

// --- [EDITS]

typedef struct rasm_rhino_height {
    double parameter;
    double distance;
} rasm_rhino_height;

typedef struct rasm_rhino_curve_offset {
    const void* surface;
    const rasm_rhino_height* _Nullable heights;
    size_t height_count;
    double tolerance;
} rasm_rhino_curve_offset;

typedef struct rasm_rhino_curve_symmetrize {
    rasm_rhino_plane plane;
    double radius;
    double tolerance;
    bool rotate;
    uint8_t reserved[7];
} rasm_rhino_curve_symmetrize;

typedef union rasm_rhino_curve_edit_data {
    rasm_rhino_curve_offset offset;
    rasm_rhino_curve_symmetrize symmetrize;
} rasm_rhino_curve_edit_data;

typedef struct rasm_rhino_curve_edit {
    rasm_rhino_curve_edit_kind kind;
    uint32_t reserved;
    rasm_rhino_curve_edit_data data;
} rasm_rhino_curve_edit;

// --- [OVERLAPS]

typedef struct rasm_rhino_overlap {
    rasm_rhino_plane plane;
    double tolerance;
    const void* _Nullable locked;
    rasm_rhino_overlap_mode mode;
    bool locked_alone;
    uint8_t reserved[3];
    rasm_rhino_cancellation cancellation;
} rasm_rhino_overlap;

typedef struct rasm_rhino_overlap_fate {
    const rasm_rhino_component_index* _Nullable segments;
    size_t segment_count;
    void* _Nullable replacement;
    int32_t object;
    bool entire;
    uint8_t reserved[3];
} rasm_rhino_overlap_fate;

// --- [SURFACE_CURVES]

typedef struct rasm_rhino_surface_node {
    rasm_rhino_vector2d uv;
    double parameter;
    bool fixed;
    uint8_t reserved[7];
} rasm_rhino_surface_node;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [EDITS]

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_curve_edit_apply(const void* curve, const rasm_rhino_curve_edit* edit, void* _Nullable* _Nonnull result);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_curve_symmetry_read(const void* curve, double tolerance, double angle_tolerance, rasm_rhino_rows planes);

// --- [OVERLAPS]

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_overlaps_read(const void* geometries, const rasm_rhino_overlap* options, rasm_rhino_rows fates);

// --- [SURFACE_CURVES]

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_surface_curve_solve(
    const void* surface, const rasm_rhino_surface_node* nodes, size_t count, const double* _Nullable tolerances, int32_t levels, bool periodic, rasm_rhino_rows solved);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
