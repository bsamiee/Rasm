#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/values/buffers.h"
#include "rhino/values/errors.h"
#include "rhino/values/identities.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum rhino_snapshot_change_kind : uint32_t {
    rhino_snapshot_change_kind_texts,
    rhino_snapshot_change_kind_client_data,
    rhino_snapshot_change_kind_client_partial_restore
} rhino_snapshot_change_kind;

typedef struct rhino_snapshot_texts {
    const rhino_text_pair* _Nullable pairs;
    size_t count;
    bool replaces;
    uint8_t reserved[7];
} rhino_snapshot_texts;

typedef struct rhino_snapshot_client_data {
    rhino_uuid client;
    const uint8_t* _Nullable data;
    size_t length;
} rhino_snapshot_client_data;

typedef struct rhino_snapshot_client_partial_restore {
    rhino_uuid client;
    bool partial;
    uint8_t reserved[7];
} rhino_snapshot_client_partial_restore;

typedef union rhino_snapshot_change_data {
    rhino_snapshot_texts texts;
    rhino_snapshot_client_data client_data;
    rhino_snapshot_client_partial_restore client_partial_restore;
} rhino_snapshot_change_data;

typedef struct rhino_snapshot_change {
    rhino_text name;
    rhino_snapshot_change_kind kind;
    uint32_t reserved;
    rhino_snapshot_change_data data;
} rhino_snapshot_change;

typedef enum rhino_snapshot_read_kind : uint32_t { rhino_snapshot_read_kind_clients, rhino_snapshot_read_kind_client_data, rhino_snapshot_read_kind_thumbnail } rhino_snapshot_read_kind;

typedef struct rhino_snapshot_client {
    rhino_uuid id;
    rhino_text name;
    rhino_text category;
    bool enabled;
    bool partial;
    uint8_t reserved[6];
} rhino_snapshot_client;

typedef struct rhino_snapshot_request {
    rhino_text name;
    rhino_uuid client;
    int32_t width;
    int32_t height;
    rhino_snapshot_read_kind kind;
    uint32_t reserved;
} rhino_snapshot_request;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rhino_status rhino_snapshot_hold_add(rhino_session* session, uint32_t document, rhino_handle* handle);

[[gnu::nothrow]] rhino_status rhino_snapshot_hold_restore(rhino_session* session, rhino_handle handle);

[[gnu::nothrow]] rhino_status rhino_snapshot_change_apply(uint32_t document, const rhino_snapshot_change* change);

[[gnu::nothrow]] rhino_status rhino_snapshot_read(uint32_t document, const rhino_snapshot_request* request, rhino_rows rows);

[[gnu::nothrow]] rhino_status rhino_snapshot_camera_read(uint32_t document, rhino_text name, void* viewport);

[[gnu::nothrow]] rhino_status rhino_snapshot_view_read(uint32_t document, rhino_text name, void* view);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
