#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/values/errors.h"
#include "rhino/values/geometry.h"
#include "rhino/values/objects.h"
#include "rhino/values/rows.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_grip_drag {
    rasm_rhino_object owner;
    const int32_t* grips;
    size_t count;
    rasm_rhino_line pointer;
    rasm_rhino_vector delta;
    rasm_rhino_uuid viewport;
} rasm_rhino_grip_drag;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_grips_commit(uint32_t document, const rasm_rhino_uuid* objects, size_t count, bool copies, bool regroups, rasm_rhino_rows ids);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_grips_drag(const rasm_rhino_grip_drag* drag);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_cage_grip_read(rasm_rhino_object object, int32_t cv_i, int32_t cv_j, int32_t cv_k, int32_t* grip);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
