#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/values/errors.h"
#include "rhino/values/geometry.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_cage {
    rasm_rhino_xform unit_to_world;
    int32_t order[3];
    int32_t cv_count[3];
    bool rational;
    uint8_t reserved[7];
} rasm_rhino_cage;

typedef struct rasm_rhino_cage_definition {
    rasm_rhino_cage dimensions;
    const double* _Nullable homogeneous_points;
    size_t coordinate_count;
    const double* _Nullable knots;
    size_t knot_count;
    const uint8_t* _Nullable localizers;
    size_t localizer_size;
} rasm_rhino_cage_definition;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_cage_read(const void* geometry, rasm_rhino_cage* cage, void* homogeneous_points, void* knots, void* _Nullable localizers);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_cage_refine(
    const rasm_rhino_cage_definition* definition, int32_t direction, double knot, int32_t multiplicity, rasm_rhino_cage* cage, void* homogeneous_points, void* knots);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_cage_section_create(const rasm_rhino_cage_definition* definition, int32_t direction, double parameter, void* _Nullable* _Nonnull surface);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
