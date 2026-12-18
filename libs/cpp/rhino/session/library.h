#pragma once

#include <stdint.h>

#include "rhino/events/events.h"
#include "rhino/values/errors.h"
#include "rhino/values/identities.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum rhino_hold_kind : uint32_t { rhino_hold_kind_snapshot, rhino_hold_kind_history_recording, rhino_hold_kind_content_changes, rhino_hold_kind_main_loop } rhino_hold_kind;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rhino_content_hold {
    int32_t expected_changes;
    bool wait_cursor;
    uint8_t reserved[3];
} rhino_content_hold;

typedef union rhino_hold_data {
    uint32_t document;
    rhino_content_hold contents;
} rhino_hold_data;

typedef struct rhino_hold {
    rhino_hold_kind kind;
    rhino_hold_data data;
} rhino_hold;

typedef struct rhino_documents {
    uint32_t modeless;
    uint32_t target;
} rhino_documents;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LIBRARY]

[[gnu::nothrow]] rhino_status rhino_interface_verify(uint64_t digest);

[[gnu::nothrow]] rhino_status rhino_open(rhino_uuid product, rhino_session* _Nullable* _Nonnull session);

[[gnu::nothrow]] void rhino_close(rhino_session* _Nullable session);

[[gnu::nothrow]] rhino_status rhino_release(rhino_session* session, rhino_handle handle);

// --- [DOCUMENTS]

[[gnu::nothrow]] rhino_status rhino_documents_read(rhino_documents* documents);

[[gnu::nothrow]] rhino_status rhino_document_close(uint32_t document);

// --- [HOLDS]

[[gnu::nothrow]] rhino_status rhino_hold_add(rhino_session* session, const rhino_hold* hold, rhino_handle* handle);

[[gnu::nothrow]] rhino_status rhino_hold_restore(rhino_session* session, rhino_handle handle);

// --- [WATCHES]

[[gnu::nothrow]] rhino_status rhino_watch_register(rhino_session* session, const rhino_watch* watch, rhino_watch_callbacks callbacks, rhino_handle* handle);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
