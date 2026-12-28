#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/buffers.h"
#include "rhino/errors.h"
#include "rhino/geometry.h"
#include "rhino/identities.h"
#include "rhino/sdk.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [VALUES] --------------------------------------------------------------------------

enum : int32_t { rhino_hidden_line_perspective_clip_count = 5 };

// --- [TYPES] ---------------------------------------------------------------------------

// --- [OFFSETS]

typedef struct rhino_height {
    double parameter;
    double distance;
} rhino_height;

typedef struct rhino_curve_offset {
    const ON_Geometry* surface;
    const rhino_height* _Nullable heights;
    size_t height_count;
    double tolerance;
    size_t max_control_points;
    uint32_t max_refinements;
    uint32_t reserved;
    rhino_cancellation cancellation;
} rhino_curve_offset;

typedef enum rhino_curve_offset_stop : uint32_t {
    rhino_curve_offset_stop_unavailable,
    rhino_curve_offset_stop_converged,
    rhino_curve_offset_stop_cancelled,
    rhino_curve_offset_stop_refinement_limit,
    rhino_curve_offset_stop_control_point_limit,
    rhino_curve_offset_stop_stalled
} rhino_curve_offset_stop;

typedef struct rhino_curve_offset_report {
    double sampled_deviation;
    int32_t spine_control_points;
    uint32_t refinements;
    rhino_curve_offset_stop stop;
    uint32_t reserved;
} rhino_curve_offset_report;

// --- [SYMMETRY]

typedef struct rhino_curve_symmetry {
    rhino_plane plane;
    double radius;
    double tolerance;
    bool rotate;
    uint8_t reserved[7];
} rhino_curve_symmetry;

// --- [OVERLAPS]

typedef enum rhino_overlap_mode : uint32_t { rhino_overlap_mode_whole_curves, rhino_overlap_mode_segments, rhino_overlap_mode_partial } rhino_overlap_mode;

typedef struct rhino_overlap {
    rhino_plane plane;
    double tolerance;
    const ON_Geometry* _Nonnull const* _Nullable locked;
    size_t locked_count;
    rhino_overlap_mode mode;
    bool locked_alone;
    uint8_t reserved[3];
    rhino_cancellation cancellation;
} rhino_overlap;

typedef struct rhino_overlap_fate {
    const rhino_component_index* _Nullable segments;
    size_t segment_count;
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

typedef struct rhino_surface_curve_options {
    const double* _Nullable tolerances;
    size_t max_samples;
    double fitting_tolerance;
    int32_t levels;
    bool periodic;
    uint8_t reserved[3];
} rhino_surface_curve_options;

typedef struct rhino_surface_sample {
    rhino_vector2d uv;
    double parameter;
    int32_t node;
    uint32_t reserved;
} rhino_surface_sample;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rhino_status rhino_curve_offset_normal(const ON_Geometry* curve, const rhino_curve_offset* offset, rhino_curve_offset_report* report, ON_Geometry* _Nullable* _Nonnull result);

[[gnu::nothrow]] rhino_status rhino_curve_symmetrize(const ON_Geometry* curve, const rhino_curve_symmetry* symmetry, ON_Geometry* _Nullable* _Nonnull result);

[[gnu::nothrow]] rhino_status rhino_curve_symmetries_read(const ON_Geometry* curve, double tolerance, double angle_tolerance_radians, rhino_rows planes);

[[gnu::nothrow]] rhino_status rhino_overlaps_read(const ON_Geometry* _Nonnull const* _Nullable geometries, size_t count, const rhino_overlap* options, rhino_rows fates);

[[gnu::nothrow]] rhino_status rhino_surface_curve_solve(
    const ON_Geometry* surface, const rhino_surface_node* _Nullable nodes, size_t count, const rhino_surface_curve_options* options, rhino_rows samples, ON_Geometry* _Nullable* _Nullable curve);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
