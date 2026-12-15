#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/values/cancellation.h"
#include "rhino/values/errors.h"
#include "rhino/values/geometry.h"
#include "rhino/values/pixels.h"
#include "rhino/values/rows.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum rasm_rhino_mesh_boolean_kind : uint32_t {
    rasm_rhino_mesh_boolean_kind_union,
    rasm_rhino_mesh_boolean_kind_intersection,
    rasm_rhino_mesh_boolean_kind_difference,
    rasm_rhino_mesh_boolean_kind_split
} rasm_rhino_mesh_boolean_kind;

typedef enum rasm_rhino_mesh_boolean_fact_kind : uint32_t {
    rasm_rhino_mesh_boolean_fact_kind_open_cut_end,
    rasm_rhino_mesh_boolean_fact_kind_unmerged_pair,
    rasm_rhino_mesh_boolean_fact_kind_open_result,
    rasm_rhino_mesh_boolean_fact_kind_failed_pair
} rasm_rhino_mesh_boolean_fact_kind;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_mesh_boolean {
    rasm_rhino_mesh_boolean_kind kind;
    bool completes_open_cuts;
    bool resolves_self_intersections;
    uint8_t reserved[2];
    double tolerance;
    double overlap_tolerance;
    rasm_rhino_cancellation cancellation;
} rasm_rhino_mesh_boolean;

typedef struct rasm_rhino_mesh_boolean_fact {
    rasm_rhino_point point;
    int32_t first;
    int32_t second;
    rasm_rhino_mesh_boolean_fact_kind kind;
    uint32_t reserved;
} rasm_rhino_mesh_boolean_fact;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_mesh_join_create(const void* meshes, const rasm_rhino_color* _Nullable missing_colors, size_t count, void* _Nullable* _Nonnull result);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_mesh_boolean_create(const void* first, const void* _Nullable second, const rasm_rhino_mesh_boolean* boolean, void* meshes, rasm_rhino_rows facts);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
