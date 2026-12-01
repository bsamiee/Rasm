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
    RasmRhinoPickFlagBitsIgnoreSelectionState = 1U << 2U,
    RasmRhinoPickFlagBitsIgnoreLocking = 1U << 3U,
    RasmRhinoPickFlagBitsIgnoreVisibility = 1U << 4U,
} RasmRhinoPickFlagBits;

typedef uint32_t RasmRhinoPickFlags;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct RasmRhinoPickFilterHandle {
    RasmRhinoHandle handle;
} RasmRhinoPickFilterHandle;

typedef struct RasmRhinoPickRules {
    uint32_t object_types;
    uint32_t geometry_attributes;
} RasmRhinoPickRules;

typedef struct RasmRhinoPickFilterEvent {
    RasmRhinoObject object;
    RasmRhinoPickFilterHandle filter;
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

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_input_pick_filter_add(RasmRhinoSession* _Nonnull session,
                                                                          RasmRhinoPickRules rules,
                                                                          const RasmRhinoPickFilterCallbacks* _Nullable callbacks,
                                                                          RasmRhinoPickFilterHandle* _Nonnull filter);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_input_pick_filter_remove(RasmRhinoSession* _Nonnull session, RasmRhinoPickFilterHandle filter);

#ifdef __cplusplus
}
#endif
