#pragma once

#include "rhino/values/errors.h"
#include "rhino/values/identities.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rhino_status rhino_open(rhino_uuid product, rhino_session* _Nullable* _Nonnull session);

[[gnu::nothrow]] void rhino_close(rhino_session* _Nullable session);

[[gnu::nothrow]] rhino_status rhino_release(rhino_session* session, rhino_handle handle);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
