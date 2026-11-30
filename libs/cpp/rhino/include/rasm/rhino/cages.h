#pragma once

#include <rasm/rhino/scripting.h>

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

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_cage_add(uint32_t document, RasmRhinoCage cage, RasmRhinoUuid* _Nonnull id);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_cage_replace(RasmRhinoObject object, RasmRhinoCage cage);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_cage_read(RasmRhinoObject object, RasmRhinoCageStructure* _Nonnull structure, void* _Nonnull points, void* _Nonnull weights, void* _Nonnull knots);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_cage_create_control(RasmRhinoCage cage, void* _Nullable* _Nonnull control);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_cage_capture(RasmRhinoObject control, RasmRhinoUuid captive);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_cage_turn_on_captive_grips(RasmRhinoObject control, RasmRhinoUuid captive);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_cage_read_control(RasmRhinoObject captive, RasmRhinoUuid* _Nonnull control);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_cage_read_captives(RasmRhinoObject control, void* _Nonnull captives);

#ifdef __cplusplus
}
#endif
