#pragma once

#include "rhino/runtime/runtime.h"

#ifdef __cplusplus
extern "C" {
#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_grips_enable(RasmRhinoSession* _Nonnull session, RasmRhinoHandle list, RasmRhinoObject object, RasmRhinoHandle* _Nonnull host);

#ifdef __cplusplus
}
#endif
