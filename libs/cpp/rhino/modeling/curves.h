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

typedef enum rhino_curve_offset_stop : uint32_t {
    rhino_curve_offset_stop_unavailable,
    rhino_curve_offset_stop_converged,
    rhino_curve_offset_stop_cancelled,
    rhino_curve_offset_stop_refinement_limit,
    rhino_curve_offset_stop_control_point_limit,
    rhino_curve_offset_stop_stalled
} rhino_curve_offset_stop;

// --- [OVERLAPS]

typedef enum rhino_overlap_mode : uint32_t { rhino_overlap_mode_whole_curves, rhino_overlap_mode_segments, rhino_overlap_mode_partial } rhino_overlap_mode;

// --- [DIFFERENTIALS]

typedef enum __attribute__((flag_enum)) rhino_curve_differential_flags : uint32_t {
    rhino_curve_differential_flags_none = 0U,
    rhino_curve_differential_flags_tangent = 1U << 0U,
    rhino_curve_differential_flags_curvature = 1U << 1U,
    rhino_curve_differential_flags_jerk = 1U << 2U,
    rhino_curve_differential_flags_yank = 1U << 3U,
    rhino_curve_differential_flags_torsion = 1U << 4U
} rhino_curve_differential_flags;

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

typedef struct rhino_curve_offset_options {
    size_t max_control_points;
    uint32_t max_refinements;
    uint32_t reserved;
    rhino_cancellation cancellation;
} rhino_curve_offset_options;

typedef struct rhino_curve_offset_report {
    double sampled_deviation;
    int32_t spine_control_points;
    uint32_t refinements;
    rhino_curve_offset_stop stop;
    uint32_t reserved;
} rhino_curve_offset_report;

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

// --- [DIFFERENTIALS]

typedef struct rhino_curve_differentials {
    rhino_vector tangent;
    rhino_vector curvature;
    rhino_vector jerk;
    rhino_vector yank;
    double torsion;
    rhino_curve_differential_flags defined;
    uint32_t reserved;
} rhino_curve_differentials;

// --- [SURFACE_CURVES]

typedef struct rhino_surface_node {
    rhino_vector2d uv;
    double parameter;
    bool fixed;
    uint8_t reserved[7];
} rhino_surface_node;

typedef struct rhino_surface_curve_options {
    const double* _Nullable tolerances;
    size_t max_samples;
    double fitting_tolerance;
    int32_t levels;
    bool periodic;
    uint8_t reserved[3];
} rhino_surface_curve_options;

typedef struct rhino_surface_anchor {
    int32_t input_index;
    int32_t sample_index;
} rhino_surface_anchor;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [EDITS]

[[gnu::nothrow]] rhino_status rhino_curve_edit_apply(const void* curve, const rhino_curve_edit* edit, void* _Nullable* _Nonnull result);

[[gnu::nothrow]] rhino_status rhino_curve_offset_normal(
    const void* curve, const rhino_curve_offset* offset, uint32_t max_refinements, rhino_cancellation cancellation, void* _Nullable* _Nonnull result);

[[gnu::nothrow]] rhino_status rhino_curve_offset_normal_solve(
    const void* curve, const rhino_curve_offset* offset, const rhino_curve_offset_options* options, rhino_curve_offset_report* report, void* _Nullable* _Nonnull result);

[[gnu::nothrow]] rhino_status rhino_curve_symmetry_read(const void* curve, double tolerance, double angle_tolerance, rhino_rows planes);

// --- [OVERLAPS]

[[gnu::nothrow]] rhino_status rhino_overlaps_read(const void* geometries, const rhino_overlap* options, rhino_rows fates);

[[gnu::nothrow]] rhino_status rhino_overlaps_read_owned(const void* geometries, const rhino_overlap* options, rhino_owned_rows fates);

// --- [HIDDEN_LINES]

[[gnu::nothrow]] int32_t rhino_hidden_line_perspective_clip_count();

// --- [DIFFERENTIALS]

[[gnu::nothrow]] rhino_status rhino_curve_differentials_read(const rhino_vector* _Nullable derivatives, size_t count, rhino_curve_differentials* result);

// --- [SURFACE_CURVES]

[[gnu::nothrow]] rhino_status rhino_surface_curve_solve(
    const void* surface, const rhino_surface_node* nodes, size_t count, const double* _Nullable tolerances, int32_t levels, bool periodic, rhino_rows solved);

[[gnu::nothrow]] rhino_status rhino_surface_curve_solve_with_anchors(const void* surface,
    const rhino_surface_node* nodes,
    size_t count,
    const rhino_surface_curve_options* options,
    const rhino_rows* _Nullable solved,
    const rhino_rows* _Nullable anchors,
    void* _Nullable* _Nullable curve);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
