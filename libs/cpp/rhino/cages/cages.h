#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/runtime/runtime.h"

RASM_RHINO_BEGIN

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

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_cages_cage_set(RasmRhinoObject object, RasmRhinoCage cage, RasmRhinoUuid* id);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_cages_cage_read(const void* geometry, RasmRhinoCage* cage, void* points, void* weights);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_cages_morph_control_create(RasmRhinoCage cage, const RasmRhinoLocalizer* _Nullable localizers, size_t count, void* _Nullable* _Nonnull control);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_cages_captives_capture(RasmRhinoObject object, const void* joining, void* captives, RasmRhinoUuid* control);

RASM_RHINO_END
