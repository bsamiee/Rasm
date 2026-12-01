#pragma once

#include "rhino/runtime/runtime.h"

#ifdef __cplusplus
extern "C" {
#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_render_session_document_read(RasmRhinoUuid render_session, uint32_t* _Nonnull document);

#ifdef __cplusplus
}
#endif
