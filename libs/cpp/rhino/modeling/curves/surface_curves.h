#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/values/errors.h"
#include "rhino/values/records.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_surface_node {
    rasm_rhino_vector2d uv;
    double parameter;
    bool fixed;
    uint8_t reserved[7];
} rasm_rhino_surface_node;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_surface_curve_solve(
    const void* surface, const rasm_rhino_surface_node* nodes, size_t count, const double* _Nullable tolerances, int32_t levels, bool periodic, rasm_rhino_rows solved);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
