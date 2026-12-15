#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/values/errors.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum rasm_rhino_mesh_field : uint32_t {
    rasm_rhino_mesh_field_voronoi,
    rasm_rhino_mesh_field_topology_voronoi,
    rasm_rhino_mesh_field_gaussian,
    rasm_rhino_mesh_field_gaussian_boundary,
    rasm_rhino_mesh_field_dihedral_mean,
    rasm_rhino_mesh_field_dihedral_mean_boundary,
    rasm_rhino_mesh_field_laplacian_mean
} rasm_rhino_mesh_field;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_mesh_field_read(const void* mesh, rasm_rhino_mesh_field field, void* vertex_values, double* total_angle_defect);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_mesh_laplacian_read(const void* mesh, const double* input, size_t count, void* vertex_values);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
