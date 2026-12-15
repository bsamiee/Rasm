#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/modeling/breps/edge_chains.h"
#include "rhino/values/errors.h"
#include "rhino/values/records.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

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

// --- [MODELS] --------------------------------------------------------------------------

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

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_loft_create(const rasm_rhino_loft* loft, const rasm_rhino_loft_section* sections, size_t count, void* geometries);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
