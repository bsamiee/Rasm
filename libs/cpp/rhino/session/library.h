#pragma once

#include <stdint.h>

#include "rhino/values/errors.h"
#include "rhino/values/identities.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct rhino_documents {
    uint32_t modeless;
    uint32_t target;
} rhino_documents;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SESSIONS]

[[gnu::nothrow]] rhino_status rhino_open(rhino_uuid product, rhino_session* _Nullable* _Nonnull session);

[[gnu::nothrow]] void rhino_close(rhino_session* _Nullable session);

[[gnu::nothrow]] rhino_status rhino_release(rhino_session* session, rhino_handle handle);

// --- [DOCUMENTS]

[[gnu::nothrow]] rhino_status rhino_documents_read(rhino_documents* documents);

[[gnu::nothrow]] rhino_status rhino_document_close(uint32_t document);

// --- [HOLDS]

[[gnu::nothrow]] rhino_status rhino_snapshot_hold_add(rhino_session* session, uint32_t document, rhino_handle* handle);

[[gnu::nothrow]] rhino_status rhino_snapshot_hold_restore(rhino_session* session, rhino_handle handle);

[[gnu::nothrow]] rhino_status rhino_history_hold_add(rhino_session* session, uint32_t document, rhino_handle* handle);

[[gnu::nothrow]] rhino_status rhino_main_loop_hold_add(rhino_session* session, rhino_handle* handle);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
