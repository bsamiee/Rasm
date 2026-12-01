#pragma once

#include <stdint.h>

#include "rhino/runtime/runtime.h"

#ifdef __cplusplus
extern "C" {
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum RasmRhinoPickStyle {
    RasmRhinoPickStyleNone,
    RasmRhinoPickStylePointPick,
    RasmRhinoPickStyleWindowPick,
    RasmRhinoPickStyleCrossingPick,
} RasmRhinoPickStyle;

typedef enum RasmRhinoPickMode {
    RasmRhinoPickModeWireframe = 1,
    RasmRhinoPickModeShaded = 2,
} RasmRhinoPickMode;

typedef enum RasmRhinoPickFlagBits {
    RasmRhinoPickFlagBitsSubObjectSelection = 1U << 0U,
    RasmRhinoPickFlagBitsPickGroups = 1U << 1U,
} RasmRhinoPickFlagBits;

typedef uint32_t RasmRhinoPickFlags;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct RasmRhinoPickFilterEvent {
    uint32_t* _Nonnull accepted;
    uint32_t object;
    uint32_t object_type;
    uint32_t view;
    RasmRhinoPickStyle style;
    RasmRhinoPickMode mode;
    RasmRhinoPickFlags flags;
} RasmRhinoPickFilterEvent;

typedef struct RasmRhinoPickFilterCallbacks {
    RasmRhinoStatus (*_Nonnull on)(void* _Nonnull context, const RasmRhinoPickFilterEvent* _Nonnull event);
    void (*_Nonnull released)(void* _Nonnull context);
    void* _Nonnull context;
} RasmRhinoPickFilterCallbacks;

// --- [OPERATIONS] ----------------------------------------------------------------------

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_input_pick_filter_register(RasmRhinoSession* _Nonnull session, RasmRhinoPickFilterCallbacks callbacks, RasmRhinoHandle* _Nonnull filter);

#ifdef __cplusplus
}
#endif
