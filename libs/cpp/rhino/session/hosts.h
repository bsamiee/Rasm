#pragma once

#include <stdint.h>

#include "rhino/interactive/hosts/hosts.h"
#include "rhino/values/errors.h"
#include "rhino/values/records.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_host_add(rasm_rhino_session* session, rasm_rhino_handle list, const rasm_rhino_host* host, rasm_rhino_handle* handle);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_host_rebind(rasm_rhino_session* session, rasm_rhino_handle host, rasm_rhino_uuid from, rasm_rhino_uuid to);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_host_focus(rasm_rhino_session* session, uint32_t document);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_host_widgets_read(rasm_rhino_session* session, rasm_rhino_object object, rasm_rhino_rows handles);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
