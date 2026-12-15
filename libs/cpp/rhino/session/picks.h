#pragma once

#include "rhino/interactive/picks/filters.h"
#include "rhino/values/errors.h"
#include "rhino/values/records.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_pick_filter_register(
    rasm_rhino_session* session, const rasm_rhino_pick_filter* filter, rasm_rhino_pick_filter_callbacks callbacks, rasm_rhino_handle* handle);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
