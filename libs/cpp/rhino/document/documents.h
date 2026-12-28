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

typedef struct rhino_documents {
    uint32_t modeless;
    uint32_t target;
} rhino_documents;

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

typedef enum rhino_write_state : uint32_t { rhino_write_state_idle, rhino_write_state_writing, rhino_write_state_succeeded, rhino_write_state_failed, rhino_write_state_canceled } rhino_write_state;

typedef struct rhino_file_write {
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
} rhino_file_write;

typedef struct rhino_undo_records {
    uint64_t bytes;
    uint32_t count;
    uint32_t culled;
} rhino_undo_records;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rhino_status rhino_documents_read(rhino_documents* documents);

[[gnu::nothrow]] rhino_status rhino_document_close(uint32_t document);

[[gnu::nothrow]] rhino_status rhino_page_view_groups_sort(uint32_t document, const int32_t* _Nullable indices, size_t count, int32_t* refused);

// --- [FILES]

[[gnu::nothrow]] rhino_status rhino_document_file_write(
    uint32_t document, const CRhinoFileWriteOptions* options, rhino_text path, rhino_write_flags stated, rhino_write_flags values, rhino_rows write);

[[gnu::nothrow]] rhino_status rhino_document_file_write_read(uint32_t document, rhino_rows write);

// --- [UNDO]

[[gnu::nothrow]] rhino_status rhino_undo_records_cull(uint32_t document, uint32_t kept, size_t budget, rhino_undo_records* records);

// --- [SNAPSHOTS]

[[gnu::nothrow]] rhino_status rhino_snapshot_view_read(uint32_t document, rhino_text name, ON_3dmView* view);

[[gnu::nothrow]] rhino_status rhino_snapshot_data_read(uint32_t document, rhino_text name, rhino_uuid client, rhino_rows bytes);

[[gnu::nothrow]] rhino_status rhino_snapshot_table_read(uint32_t document, rhino_rows text);

[[gnu::nothrow]] rhino_status rhino_snapshot_data_write(uint32_t document, rhino_text name, rhino_uuid client, const uint8_t* _Nullable bytes, size_t count);

[[gnu::nothrow]] rhino_status rhino_snapshot_client_partial_restore_set(uint32_t document, rhino_text name, rhino_uuid client, const bool* _Nullable partial, bool* held);

[[gnu::nothrow]] rhino_status rhino_snapshot_temporary_save(rhino_session* session, uint32_t document, rhino_handle* handle);

[[gnu::nothrow]] rhino_status rhino_snapshot_temporary_restore(rhino_session* session, rhino_handle handle);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
