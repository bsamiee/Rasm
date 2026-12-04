#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/runtime/runtime.h"

RASM_RHINO_BEGIN

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum RasmRhinoEventKind : uint32_t {
    RasmRhinoEventKindUpdateObjectMesh,
    RasmRhinoEventKindDeleteLayerCheck,
    RasmRhinoEventKindAliasTable,
    RasmRhinoEventKindObjectReplaced,
    RasmRhinoEventKindChangeObjectSelectState,
    RasmRhinoEventKindDisplayModeSettingsChanged,
    RasmRhinoEventKindBeforePostReadViewUpdate,
    RasmRhinoEventKindModelessUserInterfaceDocChanged,
    RasmRhinoEventKindTargetDocChanged,
    RasmRhinoEventKindUiFileOpen,
    RasmRhinoEventKindUiFileClosed,
    RasmRhinoEventKindUiFileMacroNew,
    RasmRhinoEventKindUiFileMacroDelete,
    RasmRhinoEventKindUiFileMacroModified,
    RasmRhinoEventKindLazyTimer,
    RasmRhinoEventKindRenderingSettingsChanged,
    RasmRhinoEventKindDisplayUpdateBegin,
    RasmRhinoEventKindDisplayUpdateEnded,
    RasmRhinoEventKindUserDataTransformed,
    RasmRhinoEventKindContentRenaming,
    RasmRhinoEventKindContentNotesChanging,
    RasmRhinoEventKindContentNotesChanged,
    RasmRhinoEventKindContentTagsChanging,
    RasmRhinoEventKindContentTagsChanged,
    RasmRhinoEventKindContentSelection,
    RasmRhinoEventKindContentAutoDeletion,
    RasmRhinoEventKindContentAddedByUser,
    RasmRhinoEventKindContentFilterChanged,
    RasmRhinoEventKindContentBlossomBegin,
    RasmRhinoEventKindContentBlossomEnd,
    RasmRhinoEventKindContentGroupIdChanged,
    RasmRhinoEventKindFactoryAdded,
    RasmRhinoEventKindAllFactoriesAdded,
    RasmRhinoEventKindFactoryDeleting,
    RasmRhinoEventKindFactoryDeleted,
    RasmRhinoEventKindRhinoSettingsChanged,
    RasmRhinoEventKindRenderingFinished,
    RasmRhinoEventKindRenderEngineStateChanged,
    RasmRhinoEventKindCustomRenderMeshesChanged,
    RasmRhinoEventKindDecalChanged,
    RasmRhinoEventKindAsynchronousBakingCompleted,
    RasmRhinoEventKindPostEffectParamChanged,
    RasmRhinoEventKindRenderWindowChannel,
    RasmRhinoEventKindRenderWindowSessionState,
    RasmRhinoEventKindRenderWindowPostEffectProgress,
    RasmRhinoEventKindRenderWindowHistogram,
    RasmRhinoEventKindRenderWindowPostEffectOnOff,
} RasmRhinoEventKind;

typedef enum RasmRhinoHeadlessFlags : uint32_t {
    RasmRhinoHeadlessFlagsNone = 0U,
    RasmRhinoHeadlessFlagsDocuments = 1U << 0U,
    RasmRhinoHeadlessFlagsApplication = 1U << 1U,
} RasmRhinoHeadlessFlags;

typedef enum RasmRhinoAliasEvent : uint32_t {
    RasmRhinoAliasEventAdded,
    RasmRhinoAliasEventDeleted,
    RasmRhinoAliasEventUndeleted,
    RasmRhinoAliasEventModified,
    RasmRhinoAliasEventSorted,
    RasmRhinoAliasEventCurrent,
} RasmRhinoAliasEvent;

typedef enum RasmRhinoRenderingInfo : uint32_t {
    RasmRhinoRenderingInfoDithering,
    RasmRhinoRenderingInfoCustomReflectiveEnvironment,
    RasmRhinoRenderingInfoRhinoSettings,
    RasmRhinoRenderingInfoBackgroundEnvironment,
    RasmRhinoRenderingInfoCustomSkylightEnvironment,
    RasmRhinoRenderingInfoGammaLinearWorkflow,
    RasmRhinoRenderingInfoPostEffects,
} RasmRhinoRenderingInfo;

typedef enum RasmRhinoRenderMeshChange : uint32_t {
    RasmRhinoRenderMeshChangeSingleObject,
    RasmRhinoRenderMeshChangeWholeDocument,
    RasmRhinoRenderMeshChangeDocumentRenderMeshes,
} RasmRhinoRenderMeshChange;

typedef enum RasmRhinoContentKind : uint32_t {
    RasmRhinoContentKindUnset,
    RasmRhinoContentKindMaterial,
    RasmRhinoContentKindEnvironment,
    RasmRhinoContentKindTexture,
} RasmRhinoContentKind;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct RasmRhinoEvent {
    const RasmRhinoUuid* _Nullable ids;
    const uint32_t* _Nullable numbers;
    const uint16_t* _Nullable text;
    int32_t* _Nullable layers;
    size_t id_count;
    size_t number_count;
    size_t text_count;
    size_t layer_count;
    size_t split;
    RasmRhinoUuid id;
    uint32_t document;
    uint32_t serial;
    uint32_t value;
    uint32_t previous;
    int32_t index;
    uint8_t flag;
} RasmRhinoEvent;

typedef struct RasmRhinoEventWatcherCallbacks {
    RasmRhinoStatus (*on)(void* context, const RasmRhinoEvent* event);
    void (*released)(void* context);
    void* context;
} RasmRhinoEventWatcherCallbacks;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] RasmRhinoStatus rasm_rhino_events_watcher_register(
    RasmRhinoSession* session, RasmRhinoEventKind kind, RasmRhinoHeadlessFlags headless, RasmRhinoUuid subject, RasmRhinoEventWatcherCallbacks callbacks, RasmRhinoHandle* handle);

RASM_RHINO_END
