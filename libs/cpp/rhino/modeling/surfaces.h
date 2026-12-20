#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/modeling/breps.h"
#include "rhino/values/buffers.h"
#include "rhino/values/errors.h"
#include "rhino/values/geometry.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

// --- [LOFTS]

typedef enum rhino_loft_kind : uint32_t { rhino_loft_kind_normal, rhino_loft_kind_loose, rhino_loft_kind_tight, rhino_loft_kind_straight, rhino_loft_kind_uniform } rhino_loft_kind;

typedef enum rhino_loft_condition : uint32_t {
    rhino_loft_condition_tight,
    rhino_loft_condition_straight,
    rhino_loft_condition_loose,
    rhino_loft_condition_natural,
    rhino_loft_condition_tangent
} rhino_loft_condition;

typedef enum rhino_loft_simplification : uint32_t { rhino_loft_simplification_none, rhino_loft_simplification_rebuild, rhino_loft_simplification_refit } rhino_loft_simplification;

// --- [BLENDS]

typedef enum rhino_multi_blend_center_kind : uint32_t {
    rhino_multi_blend_center_kind_automatic,
    rhino_multi_blend_center_kind_center,
    rhino_multi_blend_center_kind_center_and_normal,
    rhino_multi_blend_center_kind_refined
} rhino_multi_blend_center_kind;

// --- [FITS]

typedef enum rhino_fit_kind : uint32_t { rhino_fit_kind_straighten, rhino_fit_kind_linearize, rhino_fit_kind_polyline } rhino_fit_kind;

// --- [CROSSINGS]

typedef enum rhino_surface_crossing_kind : uint32_t {
    rhino_surface_crossing_kind_transverse,
    rhino_surface_crossing_kind_tangent,
    rhino_surface_crossing_kind_overlap,
    rhino_surface_crossing_kind_transverse_point,
    rhino_surface_crossing_kind_tangent_point,
    rhino_surface_crossing_kind_unknown
} rhino_surface_crossing_kind;

// --- [MODELS] --------------------------------------------------------------------------

// --- [LOFTS]

typedef struct rhino_loft_end {
    rhino_point point;
    rhino_loft_condition condition;
    rhino_tangent_direction direction;
    bool has_point;
    bool matches_tangent;
    uint8_t reserved[6];
} rhino_loft_end;

typedef struct rhino_loft_section {
    const void* curve;
    const void* _Nullable brep;
    rhino_plane plane;
    double seam;
    int32_t trim;
    bool reversed;
    bool planar;
    uint8_t reserved[2];
} rhino_loft_section;

typedef struct rhino_loft {
    rhino_loft_end start;
    rhino_loft_end end;
    double tolerance;
    double angle_tolerance;
    double refit_tolerance;
    int32_t rebuild_points;
    rhino_loft_kind kind;
    rhino_loft_simplification simplification;
    bool closed;
    bool solid;
    bool splits_at_tangents;
    uint8_t reserved;
} rhino_loft;

// --- [BLENDS]

typedef struct rhino_multi_blend {
    double tolerance;
    double angle_tolerance;
    int32_t spans;
    int32_t continuity;
    rhino_multi_blend_center_kind kind;
    int32_t max_refinements;
    rhino_point center;
    rhino_vector normal;
    double curvature_relative_tolerance;
    double curvature_zero_tolerance;
} rhino_multi_blend;

// --- [UNROLLING]

typedef struct rhino_unroll_result {
    int32_t face_index;
    int32_t source_index;
} rhino_unroll_result;

// --- [CROSSINGS]

typedef struct rhino_surface_limits {
    rhino_interval u;
    rhino_interval v;
    bool restrict_u;
    bool restrict_v;
    uint8_t reserved[6];
} rhino_surface_limits;

typedef struct rhino_surface_intersection {
    double tolerance;
    double overlap;
    double fitting;
    rhino_surface_limits a;
    rhino_surface_limits b;
} rhino_surface_intersection;

typedef struct rhino_surface_crossing {
    rhino_point point;
    rhino_vector2d uv_a;
    rhino_vector2d uv_b;
    rhino_surface_crossing_kind kind;
    int32_t curve_3d;
    int32_t curve_a;
    int32_t curve_b;
} rhino_surface_crossing;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LOFTS]

[[gnu::nothrow]] rhino_status rhino_loft_create(const rhino_loft* loft, const rhino_loft_section* sections, size_t count, void* geometries);

// --- [BLENDS]

[[gnu::nothrow]] rhino_status rhino_multi_blend_create(const void* boundaries, const rhino_multi_blend* blend, void* surfaces);

// --- [FITS]

[[gnu::nothrow]] rhino_status rhino_fit_create(const void* geometry, rhino_fit_kind kind, double tolerance, void* _Nullable* _Nonnull fit);

// --- [UNROLLING]

[[gnu::nothrow]] rhino_status rhino_unroll_read(
    const void* source, const void* _Nullable const* _Nullable marks, size_t mark_count, double absolute_tolerance, double relative_tolerance, rhino_owned_rows results);

// --- [CROSSINGS]

[[gnu::nothrow]] rhino_status rhino_surface_crossings_read(const void* first, const void* second, const rhino_surface_intersection* options, rhino_rows crossings, void* curves);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
