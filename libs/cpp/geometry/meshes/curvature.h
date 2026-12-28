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

[[gnu::nothrow]] MEANING("Largest and smallest curvature in 1/m of the surface within each radius, positive on crests, and the unit direction of the largest. All sites of the first radius come "
                         "first. Null for what is not wanted") mesh_status mesh_curvature_measure(const mesh_scene* scene,
    const mesh_site* _Nullable sites,
    size_t count,
    const float* _Nullable radii,
    size_t radius_count,
    mesh_space space,
    packed_float2* _Nullable convexities,
    packed_float3* _Nullable directions);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
