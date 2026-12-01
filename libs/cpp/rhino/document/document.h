#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/runtime/runtime.h"

#ifdef __cplusplus
extern "C" {
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum RasmRhinoLocalizerKind {
    RasmRhinoLocalizerKindControl,
    RasmRhinoLocalizerKindSphere,
    RasmRhinoLocalizerKindCylinder,
    RasmRhinoLocalizerKindBox,
    RasmRhinoLocalizerKindPlane,
} RasmRhinoLocalizerKind;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct RasmRhinoCage {
    RasmRhinoPoint box_corners[8];
    int32_t order[3];
    int32_t cv_count[3];
} RasmRhinoCage;

typedef union RasmRhinoLocalizerShape {
    RasmRhinoPoint center;
    RasmRhinoLine axis;
    RasmRhinoBoundingBox box;
    RasmRhinoPlane plane;
} RasmRhinoLocalizerShape;

typedef struct RasmRhinoLocalizer {
    RasmRhinoLocalizerKind kind;
    double support_distance;
    double falloff_distance;
    RasmRhinoLocalizerShape shape;
} RasmRhinoLocalizer;

// --- [OPERATIONS] ----------------------------------------------------------------------

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_document_display_materials_read(RasmRhinoObject object, void* _Nonnull viewports, void* _Nonnull materials);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_document_display_material_remove(RasmRhinoObject object);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_document_dimension_layer_read(uint32_t document, RasmRhinoUuid* _Nonnull layer);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_document_dimension_layer_set(uint32_t document, RasmRhinoUuid layer);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_document_cage_put(RasmRhinoObject object, RasmRhinoCage cage, RasmRhinoUuid* _Nonnull id);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_document_cage_read(const void* _Nonnull geometry, RasmRhinoCage* _Nonnull cage, void* _Nonnull points, void* _Nonnull weights);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_document_morph_control_create(RasmRhinoCage cage, const RasmRhinoLocalizer* _Nullable localizers, size_t count, void* _Nullable* _Nonnull control);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_document_captives_capture(RasmRhinoObject object, const void* _Nonnull joining, void* _Nonnull captives, RasmRhinoUuid* _Nonnull control);

#ifdef __cplusplus
}
#endif
