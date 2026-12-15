#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/values/errors.h"
#include "rhino/values/objects.h"
#include "rhino/values/rows.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_content_data_key {
    rasm_rhino_uuid plugin;
    rasm_rhino_uuid key;
} rasm_rhino_content_data_key;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_content_data_register(rasm_rhino_content_data_key key);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_content_data_read(const void* content, rasm_rhino_content_data_key key, rasm_rhino_rows bytes);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_content_data_write(const void* content, rasm_rhino_content_data_key key, const uint8_t* _Nullable data, size_t count);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
