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

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_visible_objects_read(uint32_t view, const rasm_rhino_region* _Nullable region, rasm_rhino_rows ids);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_screen_hits_read(uint32_t view, const rasm_rhino_screen_point* points, rasm_rhino_object_component* hits, size_t count);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
