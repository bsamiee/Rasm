#pragma once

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
    RasmRhinoPickFlagBitsSubobjectSelection = 1U << 0U,
    RasmRhinoPickFlagBitsGroupSelection = 1U << 1U,
} RasmRhinoPickFlagBits;

typedef uint32_t RasmRhinoPickFlags;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct RasmRhinoPickFilterHandle {
    RasmRhinoHandle handle;
} RasmRhinoPickFilterHandle;

typedef struct RasmRhinoPickFilterEvent {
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

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_input_pick_filter_add(RasmRhinoSession* _Nonnull session, RasmRhinoPickFilterCallbacks callbacks, RasmRhinoPickFilterHandle* _Nonnull filter);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_input_pick_filter_remove(RasmRhinoSession* _Nonnull session, RasmRhinoPickFilterHandle filter);

#ifdef __cplusplus
}
#endif
