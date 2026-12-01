#pragma once

#include <stdint.h>

#include "rhino/runtime/runtime.h"

#ifdef __cplusplus
extern "C" {
#endif

// --- [MODELS] --------------------------------------------------------------------------

typedef struct RasmRhinoOverlay {
    RasmRhinoUuid viewport;
    RasmRhinoUuid owner;
    uint32_t document;
} RasmRhinoOverlay;

// --- [OPERATIONS] ----------------------------------------------------------------------

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_ui_object_add(RasmRhinoSession* _Nonnull session, RasmRhinoHandle list, const RasmRhinoOverlay* _Nonnull overlay, RasmRhinoHandle* _Nonnull host);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_ui_object_focus(RasmRhinoSession* _Nonnull session, uint32_t document);

#ifdef __cplusplus
}
#endif
