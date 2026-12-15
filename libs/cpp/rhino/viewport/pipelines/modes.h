#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/values/errors.h"
#include "rhino/values/records.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_mode_row {
    rasm_rhino_text section;
    rasm_rhino_text key;
    rasm_rhino_text value;
} rasm_rhino_mode_row;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_display_mode_rows_read(const void* description, bool factory, rasm_rhino_rows rows);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_display_mode_rows_write(void* description, const rasm_rhino_mode_row* _Nullable rows, size_t count);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_display_mode_identity_set(void* description, rasm_rhino_uuid id, bool persistent);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_display_mode_pipeline_read(const void* description, rasm_rhino_uuid* pipeline);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_display_pipelines_reset(uint32_t document);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
