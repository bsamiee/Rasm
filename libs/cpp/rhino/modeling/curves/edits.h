#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/values/errors.h"
#include "rhino/values/records.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum rasm_rhino_curve_edit_kind : uint32_t { rasm_rhino_curve_edit_kind_offset_normal, rasm_rhino_curve_edit_kind_symmetrize } rasm_rhino_curve_edit_kind;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_height {
    double parameter;
    double distance;
} rasm_rhino_height;

typedef struct rasm_rhino_curve_offset {
    const void* surface;
    const rasm_rhino_height* _Nullable heights;
    size_t height_count;
} rasm_rhino_curve_offset;

typedef struct rasm_rhino_curve_symmetrize {
    rasm_rhino_plane plane;
    double radius;
    double tolerance;
    bool rotate;
    uint8_t reserved[7];
} rasm_rhino_curve_symmetrize;

typedef union rasm_rhino_curve_edit_data {
    rasm_rhino_curve_offset offset;
    rasm_rhino_curve_symmetrize symmetrize;
} rasm_rhino_curve_edit_data;

typedef struct rasm_rhino_curve_edit {
    rasm_rhino_curve_edit_kind kind;
    uint32_t reserved;
    rasm_rhino_curve_edit_data data;
} rasm_rhino_curve_edit;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_curve_edit_apply(const void* curve, const rasm_rhino_curve_edit* edit, void* _Nullable* _Nonnull result);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_curve_symmetry_read(const void* curve, double tolerance, double angle_tolerance, rasm_rhino_rows planes);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
