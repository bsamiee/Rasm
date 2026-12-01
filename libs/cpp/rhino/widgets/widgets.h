#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/runtime/runtime.h"

#ifdef __cplusplus
extern "C" {
#endif

// --- [MODELS] --------------------------------------------------------------------------

typedef struct RasmRhinoObjectHost {
    const RasmRhinoUuid* _Nullable associated;
    size_t associated_count;
    uint32_t document;
    uint8_t follows;
} RasmRhinoObjectHost;

// --- [OPERATIONS] ----------------------------------------------------------------------

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_widgets_object_add(RasmRhinoSession* _Nonnull session,
                                                                       RasmRhinoHandle list,
                                                                       const RasmRhinoObjectHost* _Nonnull object_host,
                                                                       RasmRhinoHandle* _Nonnull host);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_widgets_phantom_object_add(RasmRhinoSession* _Nonnull session,
                                                                               RasmRhinoHandle list,
                                                                               const RasmRhinoObjectHost* _Nonnull object_host,
                                                                               RasmRhinoHandle* _Nonnull host);

#ifdef __cplusplus
}
#endif
