#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "rhino/values/buffers.h"
#include "rhino/values/errors.h"
#include "rhino/values/events.h"
#include "rhino/values/identities.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

// --- [EVENTS]

typedef struct rhino_event {
    const rhino_uuid* _Nullable ids;
    const uint32_t* _Nullable numbers;
    int32_t* _Nullable layers;
    size_t id_count;
    size_t number_count;
    size_t layer_count;
    size_t split;
    rhino_text text;
    rhino_uuid id;
    rhino_event_kind kind;
    uint32_t document;
    uint32_t serial;
    uint32_t value;
    uint32_t previous;
    int32_t index;
    bool flag;
    uint8_t reserved[7];
} rhino_event;

// --- [WATCHES]

typedef enum __attribute__((flag_enum)) rhino_headless_flags : uint32_t {
    rhino_headless_flags_none = 0U,
    rhino_headless_flags_documents = 1U << 0U,
    rhino_headless_flags_application = 1U << 1U
} rhino_headless_flags;

typedef enum rhino_watch_delivery : uint8_t { rhino_watch_delivery_default, rhino_watch_delivery_posted, rhino_watch_delivery_sdk_phase } rhino_watch_delivery;

typedef struct rhino_watch {
#ifdef __cplusplus
    uint64_t kinds{};
    rhino_uuid subject{};
    rhino_headless_flags headless{};
    bool answers{};
    rhino_watch_delivery delivery = rhino_watch_delivery_default;
    uint8_t reserved[2]{};
#else
    uint64_t kinds;
    rhino_uuid subject;
    rhino_headless_flags headless;
    bool answers;
    rhino_watch_delivery delivery;
    uint8_t reserved[2];
#endif
} rhino_watch;

typedef struct rhino_watch_callbacks {
    rhino_status (*on)(void* context, const rhino_event* event);
    void (*_Nullable released)(void* context);
    void* context;
} rhino_watch_callbacks;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rhino_status rhino_main_loop_hold_add(rhino_session* session, rhino_handle* handle);

[[gnu::nothrow]] rhino_status rhino_watch_register(rhino_session* session, const rhino_watch* watch, rhino_watch_callbacks callbacks, rhino_handle* handle);

[[gnu::nothrow]] rhino_status rhino_watch_document_register(rhino_session* session, const rhino_watch* watch, uint32_t document, rhino_watch_callbacks callbacks, rhino_handle* handle);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
