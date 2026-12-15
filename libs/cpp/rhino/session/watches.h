#pragma once

#include "rhino/events/events.h"
#include "rhino/values/errors.h"
#include "rhino/values/records.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_watch_register(rasm_rhino_session* session, const rasm_rhino_watch* watch, rasm_rhino_watch_callbacks callbacks, rasm_rhino_handle* handle);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
