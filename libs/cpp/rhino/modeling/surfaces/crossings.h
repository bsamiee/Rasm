#pragma once

#include <stdint.h>

#include "rhino/values/errors.h"
#include "rhino/values/records.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum rasm_rhino_surface_crossing_kind : uint32_t {
    rasm_rhino_surface_crossing_kind_transverse,
    rasm_rhino_surface_crossing_kind_tangent,
    rasm_rhino_surface_crossing_kind_overlap,
    rasm_rhino_surface_crossing_kind_transverse_point,
    rasm_rhino_surface_crossing_kind_tangent_point,
    rasm_rhino_surface_crossing_kind_unknown
} rasm_rhino_surface_crossing_kind;

// --- [MODELS] --------------------------------------------------------------------------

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

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_surface_crossings_read(const void* first, const void* second, const rasm_rhino_surface_intersection* options, rasm_rhino_rows crossings, void* curves);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
