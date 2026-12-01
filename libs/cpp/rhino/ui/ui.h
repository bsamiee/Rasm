#pragma once

#include <stdint.h>

#include "rhino/runtime/runtime.h"

RASM_RHINO_BEGIN

// --- [MODELS] --------------------------------------------------------------------------

typedef struct RasmRhinoOverlay {
    double commit_delay;
    RasmRhinoUuid viewport;
    RasmRhinoUuid owner;
    uint32_t document;
} RasmRhinoOverlay;

// --- [OPERATIONS] ----------------------------------------------------------------------

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_ui_object_add(RasmRhinoSession* session, RasmRhinoHandle list, const RasmRhinoOverlay* overlay, RasmRhinoHandle* host);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_ui_object_focus(RasmRhinoSession* session, uint32_t document);

RASM_RHINO_END
