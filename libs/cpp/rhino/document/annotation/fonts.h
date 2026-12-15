#pragma once

#include <stdint.h>

#include "rhino/values/errors.h"
#include "rhino/values/records.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_missing_fonts_read(uint32_t document, uint32_t* missing, rasm_rhino_rows names);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
