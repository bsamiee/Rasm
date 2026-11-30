#pragma once

#include <rasm/rhino/scripting.h>

#ifdef __cplusplus
extern "C" {
#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_export_render_session_document(RasmRhinoUuid render_session, uint32_t* _Nonnull document);

#ifdef __cplusplus
}
#endif
