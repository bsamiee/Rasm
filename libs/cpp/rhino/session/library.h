#pragma once

#include <stdint.h>

#include "rhino/events/events.h"
#include "rhino/values/errors.h"
#include "rhino/values/records.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum rasm_rhino_hold_kind : uint32_t {
    rasm_rhino_hold_kind_snapshot,
    rasm_rhino_hold_kind_history_recording,
    rasm_rhino_hold_kind_content_changes,
    rasm_rhino_hold_kind_main_loop
} rasm_rhino_hold_kind;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_content_hold {
    int32_t expected_changes;
    bool wait_cursor;
    uint8_t reserved[3];
} rasm_rhino_content_hold;

typedef union rasm_rhino_hold_data {
    uint32_t document;
    rasm_rhino_content_hold contents;
} rasm_rhino_hold_data;

typedef struct rasm_rhino_hold {
    rasm_rhino_hold_kind kind;
    rasm_rhino_hold_data data;
} rasm_rhino_hold;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LIBRARY]

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_interface_verify(uint64_t digest);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_open(rasm_rhino_uuid product, rasm_rhino_session* _Nullable* _Nonnull session);

[[gnu::nothrow]] void rasm_rhino_close(rasm_rhino_session* _Nullable session);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_release(rasm_rhino_session* session, rasm_rhino_handle handle);

// --- [HOLDS]

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_hold_add(rasm_rhino_session* session, const rasm_rhino_hold* hold, rasm_rhino_handle* handle);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_hold_restore(rasm_rhino_session* session, rasm_rhino_handle handle);

// --- [WATCHES]

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_watch_register(rasm_rhino_session* session, const rasm_rhino_watch* watch, rasm_rhino_watch_callbacks callbacks, rasm_rhino_handle* handle);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
