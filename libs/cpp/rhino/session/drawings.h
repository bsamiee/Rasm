#pragma once

#include "rhino/values/errors.h"
#include "rhino/values/records.h"
#include "rhino/viewport/drawings/bitmaps.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_drawing_add(rasm_rhino_session* session, const rasm_rhino_drawing* drawing, rasm_rhino_handle* handle);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_drawing_draw(rasm_rhino_session* session, void* pipeline, rasm_rhino_handle handle, rasm_rhino_region destination);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
