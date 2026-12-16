#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/modeling/breps.h"
#include "rhino/values/errors.h"
#include "rhino/values/records.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

// --- [LOFTS]

typedef enum rasm_rhino_loft_kind : uint32_t {
    rasm_rhino_loft_kind_normal,
    rasm_rhino_loft_kind_loose,
    rasm_rhino_loft_kind_tight,
    rasm_rhino_loft_kind_straight,
    rasm_rhino_loft_kind_uniform
} rasm_rhino_loft_kind;

typedef enum rasm_rhino_loft_condition : uint32_t {
    rasm_rhino_loft_condition_tight,
    rasm_rhino_loft_condition_straight,
    rasm_rhino_loft_condition_loose,
    rasm_rhino_loft_condition_natural,
    rasm_rhino_loft_condition_tangent
} rasm_rhino_loft_condition;

typedef enum rasm_rhino_loft_simplification : uint32_t {
    rasm_rhino_loft_simplification_none,
    rasm_rhino_loft_simplification_rebuild,
    rasm_rhino_loft_simplification_refit
} rasm_rhino_loft_simplification;

// --- [BLENDS]

typedef enum rasm_rhino_multi_blend_center_kind : uint32_t {
    rasm_rhino_multi_blend_center_kind_automatic,
    rasm_rhino_multi_blend_center_kind_center,
    rasm_rhino_multi_blend_center_kind_center_and_normal
} rasm_rhino_multi_blend_center_kind;

// --- [FITS]

typedef enum rasm_rhino_fit_kind : uint32_t { rasm_rhino_fit_kind_straighten, rasm_rhino_fit_kind_linearize, rasm_rhino_fit_kind_polyline } rasm_rhino_fit_kind;

// --- [CROSSINGS]

typedef enum rasm_rhino_surface_crossing_kind : uint32_t {
    rasm_rhino_surface_crossing_kind_transverse,
    rasm_rhino_surface_crossing_kind_tangent,
    rasm_rhino_surface_crossing_kind_overlap,
    rasm_rhino_surface_crossing_kind_transverse_point,
    rasm_rhino_surface_crossing_kind_tangent_point,
    rasm_rhino_surface_crossing_kind_unknown
} rasm_rhino_surface_crossing_kind;

// --- [MODELS] --------------------------------------------------------------------------

// --- [LOFTS]

typedef struct rasm_rhino_loft_end {
    rasm_rhino_point point;
    rasm_rhino_loft_condition condition;
    rasm_rhino_tangent_direction direction;
    bool has_point;
    bool matches_tangent;
    uint8_t reserved[6];
} rasm_rhino_loft_end;

typedef struct rasm_rhino_loft_section {
    const void* curve;
    const void* _Nullable brep;
    rasm_rhino_plane plane;
    double seam;
    int32_t trim;
    bool reversed;
    bool planar;
    uint8_t reserved[2];
} rasm_rhino_loft_section;

typedef struct rasm_rhino_loft {
    rasm_rhino_loft_end start;
    rasm_rhino_loft_end end;
    double tolerance;
    double angle_tolerance;
    double refit_tolerance;
    int32_t rebuild_points;
    rasm_rhino_loft_kind kind;
    rasm_rhino_loft_simplification simplification;
    bool closed;
    bool solid;
    bool splits_at_tangents;
    uint8_t reserved;
} rasm_rhino_loft;

// --- [BLENDS]

typedef struct rasm_rhino_multi_blend {
    double tolerance;
    double angle_tolerance;
    int32_t spans;
    int32_t continuity;
    rasm_rhino_multi_blend_center_kind kind;
    uint32_t reserved;
    rasm_rhino_point center;
    rasm_rhino_vector normal;
} rasm_rhino_multi_blend;

// --- [CROSSINGS]

typedef struct rasm_rhino_surface_limits {
    rasm_rhino_interval u;
    rasm_rhino_interval v;
    bool restrict_u;
    bool restrict_v;
    uint8_t reserved[6];
} rasm_rhino_surface_limits;

typedef struct rasm_rhino_surface_intersection {
    double tolerance;
    double overlap;
    double fitting;
    rasm_rhino_surface_limits a;
    rasm_rhino_surface_limits b;
} rasm_rhino_surface_intersection;

typedef struct rasm_rhino_surface_crossing {
    rasm_rhino_point point;
    rasm_rhino_vector2d uv_a;
    rasm_rhino_vector2d uv_b;
    rasm_rhino_surface_crossing_kind kind;
    int32_t curve_index;
} rasm_rhino_surface_crossing;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LOFTS]

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_loft_create(const rasm_rhino_loft* loft, const rasm_rhino_loft_section* sections, size_t count, void* geometries);

// --- [BLENDS]

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_multi_blend_create(const void* boundaries, const rasm_rhino_multi_blend* blend, void* surfaces);

// --- [FITS]

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_fit_create(const void* geometry, rasm_rhino_fit_kind kind, double tolerance, void* _Nullable* _Nonnull fit);

// --- [CROSSINGS]

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_surface_crossings_read(const void* first, const void* second, const rasm_rhino_surface_intersection* options, rasm_rhino_rows crossings, void* curves);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
