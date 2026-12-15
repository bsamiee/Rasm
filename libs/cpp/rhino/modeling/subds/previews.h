#pragma once

#include "rhino/values/errors.h"
#include "rhino/values/records.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_subd_preview_set(rasm_rhino_object object, const void* _Nullable staged);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
