#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/errors.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct rhino_documents {
    uint32_t modeless;
    uint32_t target;
} rhino_documents;

typedef struct rhino_undo_records {
    uint64_t bytes;
    uint32_t count;
    uint32_t culled;
} rhino_undo_records;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rhino_status rhino_documents_read(rhino_documents* documents);

[[gnu::nothrow]] rhino_status rhino_document_close(uint32_t document);

[[gnu::nothrow]] rhino_status rhino_page_view_groups_sort(uint32_t document, const int32_t* _Nullable indices, size_t count);

// --- [UNDO]

[[gnu::nothrow]] rhino_status rhino_undo_records_read(uint32_t document, rhino_undo_records* records);

[[gnu::nothrow]] rhino_status rhino_undo_records_cull(uint32_t document, uint32_t kept, size_t budget, rhino_undo_records* records);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
