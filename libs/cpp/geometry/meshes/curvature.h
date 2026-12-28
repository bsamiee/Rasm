#pragma once

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) mesh_status : uint32_t { mesh_status_done, mesh_status_invalid, mesh_status_out_of_memory, mesh_status_failed } mesh_status;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] mesh_status mesh_principal_curvatures_estimate(
    const float* _Nullable positions_xyz_meters, const float* _Nullable normals_xyz, size_t vertex_count, const uint32_t* _Nullable edges, size_t edge_count, float* _Nullable max_min_per_meter);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
