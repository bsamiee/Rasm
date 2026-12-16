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

typedef enum __attribute__((flag_enum)) rasm_rhino_write_flags : uint32_t {
    rasm_rhino_write_flags_none = 0U,
    rasm_rhino_write_flags_textures = 1U << 0U,
    rasm_rhino_write_flags_temporary_file = 1U << 1U,
    rasm_rhino_write_flags_autosave = 1U << 2U
} rasm_rhino_write_flags;

typedef enum rasm_rhino_write_destination : uint32_t {
    rasm_rhino_write_destination_document,
    rasm_rhino_write_destination_export,
    rasm_rhino_write_destination_template,
    rasm_rhino_write_destination_clipboard
} rasm_rhino_write_destination;

typedef enum rasm_rhino_write_state : uint32_t { rasm_rhino_write_state_idle, rasm_rhino_write_state_writing, rasm_rhino_write_state_succeeded, rasm_rhino_write_state_failed } rasm_rhino_write_state;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_write_request {
    const void* options;
    rasm_rhino_text target;
    rasm_rhino_write_flags stated;
    rasm_rhino_write_flags values;
    uint32_t document;
    uint32_t reserved;
} rasm_rhino_write_request;

typedef struct rasm_rhino_document_write {
    rasm_rhino_uuid file_type;
    rasm_rhino_text path;
    rasm_rhino_text reason;
    rasm_rhino_write_destination destination;
    rasm_rhino_write_state state;
    uint32_t file_type_index;
    uint32_t failure;
    bool autosave;
    bool selected;
    bool batch;
    uint8_t reserved[5];
} rasm_rhino_document_write;

typedef struct rasm_rhino_file_write {
    rasm_rhino_document_write facts;
    bool accepted;
    uint8_t reserved[7];
} rasm_rhino_file_write;

typedef struct rasm_rhino_layer_look {
    rasm_rhino_color color;
    int32_t linetype_index;
    bool visible;
    uint8_t reserved[3];
} rasm_rhino_layer_look;

typedef struct rasm_rhino_linked_layer {
    rasm_rhino_uuid id;
    rasm_rhino_layer_look authored;
    rasm_rhino_layer_look current;
} rasm_rhino_linked_layer;

typedef struct rasm_rhino_documents {
    uint32_t modeless;
    uint32_t target;
} rasm_rhino_documents;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_documents_read(rasm_rhino_documents* documents);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_document_write_read(uint32_t document, rasm_rhino_rows write);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_document_file_write(const rasm_rhino_write_request* request, rasm_rhino_rows write);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_linked_layers_read(uint32_t document, rasm_rhino_uuid definition, const rasm_rhino_uuid* _Nullable nested, size_t count, rasm_rhino_rows layers);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_block_keep(uint32_t document, rasm_rhino_uuid definition, const rasm_rhino_text* _Nullable name);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
