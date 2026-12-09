#pragma once

#include <stdint.h>

#include "rhino/runtime/runtime.h"

RASM_RHINO_BEGIN

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_overlay {
    double commit_delay;
    rasm_rhino_uuid viewport;
    rasm_rhino_uuid owner;
    uint32_t document;
} rasm_rhino_overlay;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_ui_object_add(rasm_rhino_session* session, rasm_rhino_handle list, const rasm_rhino_overlay* overlay, rasm_rhino_handle* host);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_ui_object_focus(rasm_rhino_session* session, uint32_t document);

RASM_RHINO_END
