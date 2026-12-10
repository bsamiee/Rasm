#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/core/runtime.h"

RASM_RHINO_BEGIN

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_object_host {
    const rasm_rhino_uuid* _Nullable associated;
    size_t associated_count;
    uint32_t document;
    bool follows;
    uint8_t reserved[3];
} rasm_rhino_object_host;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_widgets_object_add(rasm_rhino_session* session, rasm_rhino_handle list, const rasm_rhino_object_host* object_host, rasm_rhino_handle* host);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_widgets_phantom_object_add(rasm_rhino_session* session, rasm_rhino_handle list, uint32_t document, rasm_rhino_handle* host);

RASM_RHINO_END
