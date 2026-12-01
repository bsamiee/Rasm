#pragma once

#include <stdint.h>

#include "rhino/runtime/runtime.h"

RASM_RHINO_BEGIN

// --- [TYPES] ---------------------------------------------------------------------------

typedef uint32_t RasmRhinoPickStyle;

typedef uint32_t RasmRhinoPickMode;

typedef uint32_t RasmRhinoObjectType;

typedef enum RasmRhinoPickFlagBits {
    RasmRhinoPickFlagBitsSubObjectSelection = 1U << 0U,
    RasmRhinoPickFlagBitsPickGroups = 1U << 1U,
} RasmRhinoPickFlagBits;

typedef uint32_t RasmRhinoPickFlags;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct RasmRhinoPickFilterEvent {
    uint32_t* accepted;
    uint32_t object;
    RasmRhinoObjectType object_type;
    uint32_t view;
    RasmRhinoPickStyle style;
    RasmRhinoPickMode mode;
    RasmRhinoPickFlags flags;
} RasmRhinoPickFilterEvent;

typedef struct RasmRhinoPickFilterCallbacks {
    RasmRhinoStatus (*on)(void* context, const RasmRhinoPickFilterEvent* event);
    void (*released)(void* context);
    void* context;
} RasmRhinoPickFilterCallbacks;

// --- [OPERATIONS] ----------------------------------------------------------------------

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_input_pick_filter_register(RasmRhinoSession* session, RasmRhinoPickFilterCallbacks callbacks, RasmRhinoHandle* filter);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_input_list_drag(RasmRhinoSession* session, RasmRhinoHandle handle, uint32_t document);

RASM_RHINO_END
