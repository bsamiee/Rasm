#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/values/errors.h"
#include "rhino/values/records.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum rasm_rhino_snapshot_change_kind : uint32_t {
    rasm_rhino_snapshot_change_kind_save,
    rasm_rhino_snapshot_change_kind_restore,
    rasm_rhino_snapshot_change_kind_rename,
    rasm_rhino_snapshot_change_kind_delete,
    rasm_rhino_snapshot_change_kind_texts,
    rasm_rhino_snapshot_change_kind_client_data,
    rasm_rhino_snapshot_change_kind_client_state
} rasm_rhino_snapshot_change_kind;

typedef enum rasm_rhino_snapshot_read_kind : uint32_t {
    rasm_rhino_snapshot_read_kind_clients,
    rasm_rhino_snapshot_read_kind_client_data,
    rasm_rhino_snapshot_read_kind_texts,
    rasm_rhino_snapshot_read_kind_thumbnail
} rasm_rhino_snapshot_read_kind;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_snapshot_restore {
    const rasm_rhino_uuid* _Nullable clients;
    size_t count;
    bool selected_clients;
    bool animates;
    bool warns_unsaved;
    uint8_t reserved[5];
} rasm_rhino_snapshot_restore;

typedef struct rasm_rhino_snapshot_texts {
    const rasm_rhino_text_pair* _Nullable pairs;
    size_t count;
    bool replaces;
    uint8_t reserved[7];
} rasm_rhino_snapshot_texts;

typedef struct rasm_rhino_snapshot_client_data {
    rasm_rhino_uuid client;
    const uint8_t* _Nullable data;
    size_t length;
} rasm_rhino_snapshot_client_data;

typedef struct rasm_rhino_snapshot_client_state {
    rasm_rhino_uuid client;
    bool states_enabled;
    bool enabled;
    bool states_partial;
    bool partial;
    uint8_t reserved[4];
} rasm_rhino_snapshot_client_state;

typedef union rasm_rhino_snapshot_change_data {
    rasm_rhino_snapshot_restore clients;
    rasm_rhino_text renamed;
    rasm_rhino_snapshot_texts texts;
    rasm_rhino_snapshot_client_data client_data;
    rasm_rhino_snapshot_client_state client_state;
} rasm_rhino_snapshot_change_data;

typedef struct rasm_rhino_snapshot_change {
    rasm_rhino_text name;
    rasm_rhino_snapshot_change_kind kind;
    uint32_t reserved;
    rasm_rhino_snapshot_change_data data;
} rasm_rhino_snapshot_change;

typedef struct rasm_rhino_snapshot_client {
    rasm_rhino_uuid id;
    rasm_rhino_text name;
    rasm_rhino_text category;
    bool enabled;
    bool partial;
    uint8_t reserved[6];
} rasm_rhino_snapshot_client;

typedef struct rasm_rhino_snapshot_request {
    rasm_rhino_text name;
    rasm_rhino_uuid client;
    int32_t width;
    int32_t height;
    rasm_rhino_snapshot_read_kind kind;
    uint32_t reserved;
} rasm_rhino_snapshot_request;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_snapshot_change_apply(uint32_t document, const rasm_rhino_snapshot_change* change);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_snapshot_read(uint32_t document, const rasm_rhino_snapshot_request* request, rasm_rhino_rows rows);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_snapshot_camera_read(uint32_t document, rasm_rhino_text name, void* viewport);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
