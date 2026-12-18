#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/values/buffers.h"
#include "rhino/values/errors.h"
#include "rhino/values/identities.h"
#include "rhino/values/pixels.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((flag_enum)) rhino_write_flags : uint32_t {
    rhino_write_flags_none = 0U,
    rhino_write_flags_textures = 1U << 0U,
    rhino_write_flags_temporary_file = 1U << 1U,
    rhino_write_flags_autosave = 1U << 2U
} rhino_write_flags;

typedef enum rhino_write_destination : uint32_t {
    rhino_write_destination_document,
    rhino_write_destination_export,
    rhino_write_destination_template,
    rhino_write_destination_clipboard
} rhino_write_destination;

typedef enum rhino_write_state : uint32_t { rhino_write_state_idle, rhino_write_state_writing, rhino_write_state_succeeded, rhino_write_state_failed } rhino_write_state;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rhino_write_request {
    const void* options;
    rhino_text target;
    rhino_write_flags stated;
    rhino_write_flags values;
    uint32_t document;
    uint32_t reserved;
} rhino_write_request;

typedef struct rhino_document_write {
    rhino_uuid file_type;
    rhino_text path;
    rhino_text reason;
    rhino_write_destination destination;
    rhino_write_state state;
    uint32_t file_type_index;
    uint32_t failure;
    bool autosave;
    bool selected;
    bool batch;
    uint8_t reserved[5];
} rhino_document_write;

typedef struct rhino_file_write {
    rhino_document_write facts;
    bool accepted;
    uint8_t reserved[7];
} rhino_file_write;

typedef struct rhino_layer_look {
    rhino_color color;
    int32_t linetype_index;
    bool visible;
    uint8_t reserved[3];
} rhino_layer_look;

typedef struct rhino_linked_layer {
    rhino_uuid id;
    rhino_layer_look authored;
    rhino_layer_look current;
} rhino_linked_layer;

typedef struct rhino_documents {
    uint32_t modeless;
    uint32_t target;
} rhino_documents;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rhino_status rhino_documents_read(rhino_documents* documents);

[[gnu::nothrow]] rhino_status rhino_document_close(uint32_t document);

[[gnu::nothrow]] rhino_status rhino_document_write_read(uint32_t document, rhino_rows write);

[[gnu::nothrow]] rhino_status rhino_document_file_write(const rhino_write_request* request, rhino_rows write);

[[gnu::nothrow]] rhino_status rhino_linked_layers_read(uint32_t document, rhino_uuid definition, const rhino_uuid* _Nullable nested, size_t count, rhino_rows layers);

[[gnu::nothrow]] rhino_status rhino_block_keep(uint32_t document, rhino_uuid definition, const rhino_text* _Nullable name);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
