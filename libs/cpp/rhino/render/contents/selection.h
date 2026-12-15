#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/events/events.h"
#include "rhino/values/errors.h"
#include "rhino/values/objects.h"
#include "rhino/values/rows.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_content_selection_read(uint32_t document, rasm_rhino_content_kind kind, rasm_rhino_rows ids);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_content_selection_set(uint32_t document, rasm_rhino_content_kind kind, const rasm_rhino_uuid* _Nullable ids, size_t count);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
