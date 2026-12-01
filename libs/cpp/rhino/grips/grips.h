#pragma once

#include "rhino/runtime/runtime.h"

RASM_RHINO_BEGIN

// --- [OPERATIONS] ----------------------------------------------------------------------

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_grips_enable(RasmRhinoSession* session, RasmRhinoHandle list, RasmRhinoObject object, RasmRhinoHandle* host);

RASM_RHINO_END
