#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/runtime/runtime.h"

RASM_RHINO_BEGIN

// --- [MODELS] --------------------------------------------------------------------------

typedef struct RasmRhinoObjectHost {
    const RasmRhinoUuid* _Nullable associated;
    size_t associated_count;
    uint32_t document;
    uint8_t follows;
} RasmRhinoObjectHost;

// --- [OPERATIONS] ----------------------------------------------------------------------

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_widgets_object_add(RasmRhinoSession* session, RasmRhinoHandle list, const RasmRhinoObjectHost* object_host, RasmRhinoHandle* host);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_widgets_phantom_object_add(RasmRhinoSession* session, RasmRhinoHandle list, const RasmRhinoObjectHost* object_host, RasmRhinoHandle* host);

RASM_RHINO_END
