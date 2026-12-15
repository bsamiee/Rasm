#pragma once

#include <stdint.h>

#include "rhino/values/errors.h"
#include "rhino/values/records.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_mesh_location {
    rasm_rhino_point point;
    int32_t face;
    uint32_t reserved;
    double weights[4];
} rasm_rhino_mesh_location;

typedef struct rasm_rhino_mesh_proximity {
    rasm_rhino_mesh_location a;
    rasm_rhino_mesh_location b;
} rasm_rhino_mesh_proximity;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [TREES]

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_search_tree_build(const void* geometry, rasm_rhino_cancellation cancellation);

// --- [CLOSEST_POINTS]

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_closest_points_read(const void* first, const void* second, double limit, bool threaded, rasm_rhino_mesh_proximity* pair);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
