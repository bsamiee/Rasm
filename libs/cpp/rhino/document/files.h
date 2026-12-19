#pragma once

#include <stdint.h>

#include "rhino/values/buffers.h"
#include "rhino/values/errors.h"
#include "rhino/values/identities.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((flag_enum)) rhino_write_flags : uint32_t {
    rhino_write_flags_none = 0U,
    rhino_write_flags_textures = 1U << 0U,
    rhino_write_flags_temporary_file = 1U << 1U,
    rhino_write_flags_autosave = 1U << 2U,
    rhino_write_flags_compression = 1U << 3U,
    rhino_write_flags_notes = 1U << 4U,
    rhino_write_flags_reference_models = 1U << 5U,
    rhino_write_flags_selected_subobjects = 1U << 6U,
    rhino_write_flags_batch_mode = 1U << 7U,
    rhino_write_flags_allow_headless_ui = 1U << 8U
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

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rhino_status rhino_document_write_read(uint32_t document, rhino_rows write);

[[gnu::nothrow]] rhino_status rhino_document_file_write(const rhino_write_request* request, rhino_rows write);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
