#pragma once

#include <rasm/rhino/scripting.h>

#ifdef __cplusplus
extern "C" {
#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_document_display_material(RasmRhinoObject object, RasmRhinoUuid viewport, RasmRhinoUuid* _Nonnull material);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_document_display_material_remove(RasmRhinoObject object, RasmRhinoUuid viewport);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_document_dimension_layer(uint32_t document, RasmRhinoUuid* _Nonnull layer);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_document_dimension_layer_set(uint32_t document, const RasmRhinoUuid* _Nullable layer);

#ifdef __cplusplus
}
#endif
