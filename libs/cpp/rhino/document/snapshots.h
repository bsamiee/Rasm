#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/buffers.h"
#include "rhino/errors.h"
#include "rhino/identities.h"
#include "rhino/sdk.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum rhino_snapshot_edit_kind : uint32_t { rhino_snapshot_edit_kind_texts, rhino_snapshot_edit_kind_client_data, rhino_snapshot_edit_kind_client_partial_restore } rhino_snapshot_edit_kind;

typedef struct rhino_snapshot_texts {
    const rhino_text_pair* _Nullable pairs;
    size_t count;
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

typedef union rhino_snapshot_edit_data {
    rhino_snapshot_texts texts;
    rhino_snapshot_client_data client_data;
    rhino_snapshot_client_partial_restore client_partial_restore;
} rhino_snapshot_edit_data;

typedef struct rhino_snapshot_edit {
    rhino_snapshot_edit_kind kind;
    uint32_t reserved;
    rhino_snapshot_edit_data data;
} rhino_snapshot_edit;

typedef struct rhino_snapshot_client {
    rhino_uuid id;
    rhino_text name;
    rhino_text category;
    bool enabled;
    bool partial;
    uint8_t reserved[6];
} rhino_snapshot_client;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rhino_status rhino_snapshot_clients_read(uint32_t document, rhino_text name, rhino_rows clients);

[[gnu::nothrow]] rhino_status rhino_snapshot_client_data_read(uint32_t document, rhino_text name, rhino_uuid client, rhino_rows bytes);

[[gnu::nothrow]] rhino_status rhino_snapshot_thumbnail_read(uint32_t document, rhino_text name, int32_t width, int32_t height, rhino_rows pixels);

[[gnu::nothrow]] rhino_status rhino_snapshot_view_read(uint32_t document, rhino_text name, ON_3dmView* view);

[[gnu::nothrow]] rhino_status rhino_snapshot_edit_apply(uint32_t document, rhino_text name, const rhino_snapshot_edit* edit);

[[gnu::nothrow]] rhino_status rhino_snapshot_temporary_save(rhino_session* session, uint32_t document, rhino_handle* handle);

[[gnu::nothrow]] rhino_status rhino_snapshot_temporary_restore(rhino_session* session, rhino_handle handle);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
