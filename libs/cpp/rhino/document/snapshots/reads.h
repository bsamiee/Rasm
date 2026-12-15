#pragma once

#include <stdint.h>

#include "rhino/values/errors.h"
#include "rhino/values/objects.h"
#include "rhino/values/rows.h"
#include "rhino/values/text.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum rasm_rhino_snapshot_read_kind : uint32_t {
    rasm_rhino_snapshot_read_kind_clients,
    rasm_rhino_snapshot_read_kind_client_data,
    rasm_rhino_snapshot_read_kind_texts,
    rasm_rhino_snapshot_read_kind_thumbnail
} rasm_rhino_snapshot_read_kind;

// --- [MODELS] --------------------------------------------------------------------------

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

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_snapshot_read(uint32_t document, const rasm_rhino_snapshot_request* request, rasm_rhino_rows rows);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_snapshot_camera_read(uint32_t document, rasm_rhino_text name, void* viewport);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
