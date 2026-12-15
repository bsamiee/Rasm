#pragma once

#include <stdint.h>

#include "rhino/values/errors.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_subd_patches_read(const void* subd, uint8_t size, void* regions, void* surfaces);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
