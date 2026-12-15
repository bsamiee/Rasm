#pragma once

#include <stdint.h>

#include "rhino/values/errors.h"
#include "rhino/values/objects.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_dimension_layer_read(uint32_t document, rasm_rhino_uuid* layer);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_dimension_layer_set(uint32_t document, rasm_rhino_uuid layer);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
