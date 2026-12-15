#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/values/errors.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_undo_result {
    size_t remaining_bytes;
    int32_t records_removed;
    uint32_t reserved;
} rasm_rhino_undo_result;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_undo_cull(uint32_t document, uint32_t minimum, size_t budget, rasm_rhino_undo_result* result);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
