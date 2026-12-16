#pragma once

#include <stdint.h>

#include "rhino/values/buffers.h"
#include "rhino/values/errors.h"
#include "rhino/values/geometry.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rhino_mesh_location {
    rhino_point point;
    int32_t face;
    uint32_t reserved;
    double weights[4];
} rhino_mesh_location;

typedef struct rhino_mesh_proximity {
    rhino_mesh_location a;
    rhino_mesh_location b;
} rhino_mesh_proximity;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [TREES]

[[gnu::nothrow]] rhino_status rhino_search_tree_build(const void* geometry, rhino_cancellation cancellation);

// --- [CLOSEST_POINTS]

[[gnu::nothrow]] rhino_status rhino_closest_points_read(const void* first, const void* second, double limit, bool threaded, rhino_mesh_proximity* pair);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
