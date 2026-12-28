#pragma once

#include <stddef.h>
#include <stdint.h>

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "scene.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Largest and smallest curvature in 1/m of the surface within each radius, positive on crests and 0 where no chart lies, and the unit direction of the largest. It holds for "
                         "every placement of the shape. All places of the first radius come first. Between texels the values are joined where they change by less than the error, a share of the "
                         "curvature of a ball of that radius, unless directions are wanted. Null for what is not wanted") mesh_status
mesh_curvature_measure(const mesh_places* places,
    const float* _Nullable radii,
    size_t radius_count,
    float error,
    mesh_space space,
    const uint32_t* _Nullable cancelled,
    double* _Nullable share,
    packed_float2* _Nullable convexities,
    packed_float3* _Nullable directions);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
