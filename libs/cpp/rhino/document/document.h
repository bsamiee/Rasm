#pragma once

#include <stdint.h>

#include "rhino/runtime/runtime.h"

RASM_RHINO_BEGIN

// --- [OPERATIONS] ----------------------------------------------------------------------

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_document_display_material_refs_read(RasmRhinoObject object, void* viewports, void* materials);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_document_display_material_ref_remove(RasmRhinoObject object);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_document_dimension_layer_read(uint32_t document, RasmRhinoUuid* layer);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_document_dimension_layer_set(uint32_t document, RasmRhinoUuid layer);

RASM_RHINO_END
