#pragma once

#include <stdint.h>

#include "errors.h"
#include "identities.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rhino_status rhino_interface_verify(uint64_t digest);

[[gnu::nothrow]] rhino_status rhino_session_open(rhino_uuid product, rhino_session* _Nullable* _Nonnull session);

[[gnu::nothrow]] void rhino_session_close(rhino_session* _Nullable session);

[[gnu::nothrow]] rhino_status rhino_session_release(rhino_session* session, rhino_handle handle);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
