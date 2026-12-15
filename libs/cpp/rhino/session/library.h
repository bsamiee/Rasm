#pragma once

#include <stdint.h>

#include "rhino/values/errors.h"
#include "rhino/values/handles.h"
#include "rhino/values/objects.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_interface_verify(uint64_t digest);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_open(rasm_rhino_uuid product, rasm_rhino_session* _Nullable* _Nonnull session);

[[gnu::nothrow]] void rasm_rhino_close(rasm_rhino_session* _Nullable session);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_release(rasm_rhino_session* session, rasm_rhino_handle handle);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
