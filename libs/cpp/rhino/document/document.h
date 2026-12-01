#pragma once

#include "rhino/runtime/runtime.h"

#ifdef __cplusplus
extern "C" {
#endif

// --- [MODELS] --------------------------------------------------------------------------

typedef struct RasmRhinoCageStructure {
    int32_t order[3];
    int32_t cv_count[3];
} RasmRhinoCageStructure;

typedef struct RasmRhinoCage {
    RasmRhinoPoint box_corners[8];
    RasmRhinoCageStructure structure;
} RasmRhinoCage;

// --- [OPERATIONS] ----------------------------------------------------------------------

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_document_display_material_read(RasmRhinoObject object, RasmRhinoUuid viewport, RasmRhinoUuid* _Nonnull material);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_document_display_material_remove(RasmRhinoObject object, RasmRhinoUuid viewport);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_document_dimension_layer_read(uint32_t document, RasmRhinoUuid* _Nonnull layer);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_document_dimension_layer_set(uint32_t document, const RasmRhinoUuid* _Nullable layer);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_document_cage_add(uint32_t document, RasmRhinoCage cage, RasmRhinoUuid* _Nonnull id);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_document_cage_replace(RasmRhinoObject object, RasmRhinoCage cage, RasmRhinoUuid* _Nonnull id);

__attribute__((nothrow)) RasmRhinoStatus
rasm_rhino_document_cage_read(RasmRhinoObject object, RasmRhinoCageStructure* _Nonnull structure, void* _Nonnull points, void* _Nonnull weights, void* _Nonnull knots);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_document_cage_control_create(RasmRhinoCage cage, void* _Nullable* _Nonnull control);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_document_cage_capture(RasmRhinoObject control, RasmRhinoUuid captive);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_document_cage_captive_grips_turn_on(RasmRhinoObject control, RasmRhinoUuid captive);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_document_cage_control_read(RasmRhinoObject captive, RasmRhinoUuid* _Nonnull control);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_document_cage_captives_read(RasmRhinoObject control, void* _Nonnull captives);

#ifdef __cplusplus
}
#endif
