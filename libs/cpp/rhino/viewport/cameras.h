#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/values/errors.h"
#include "rhino/values/records.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_perspective_match(uint32_t view, const rasm_rhino_point* world, const rasm_rhino_screen_point* screen, size_t count, void* viewport);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
