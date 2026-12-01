#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/runtime/runtime.h"

#ifdef __cplusplus
extern "C" {
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum RasmRhinoEventKind {
    RasmRhinoEventKindUpdateObjectMesh,
    RasmRhinoEventKindDeleteLayerCheck,
    RasmRhinoEventKindAliasTable,
    RasmRhinoEventKindObjectReplaced,
    RasmRhinoEventKindTransformObject,
    RasmRhinoEventKindAfterTransformObject,
    RasmRhinoEventKindChangeObjectSelectState,
    RasmRhinoEventKindSetActiveDetailObject,
    RasmRhinoEventKindDisplayModeChanged,
    RasmRhinoEventKindDisplayModeSettingsChanged,
    RasmRhinoEventKindBeforePostReadViewUpdate,
    RasmRhinoEventKindAfterPostReadViewUpdate,
    RasmRhinoEventKindIsIdle,
    RasmRhinoEventKindModelessUserInterfaceDocChanged,
    RasmRhinoEventKindTargetDocChanged,
    RasmRhinoEventKindPlugInSettingsChanged,
    RasmRhinoEventKindUiFileOpen,
    RasmRhinoEventKindUiFileClosed,
    RasmRhinoEventKindUiFileMacroNew,
    RasmRhinoEventKindUiFileMacroDelete,
    RasmRhinoEventKindUiFileMacroModified,
    RasmRhinoEventKindMainLoop,
    RasmRhinoEventKindViewModified,
    RasmRhinoEventKindDocUserStringChanged,
    RasmRhinoEventKindPageViewPropertiesChanged,
    RasmRhinoEventKindViewEnableDrawingChanged,
    RasmRhinoEventKindObjectAnalysisModeChanged,
    RasmRhinoEventKindDocSectionStyleTableChanged,
    RasmRhinoEventKindDocMarkupTableChanged,
    RasmRhinoEventKindDocMarkupViewChanged,
    RasmRhinoEventKindDocPageViewGroupTableChanged,
    RasmRhinoEventKindWorksessionFile,
    RasmRhinoEventKindLazyTimer,
    RasmRhinoEventKindRenderingSettingsChanged,
    RasmRhinoEventKindPostEffectSettingsChanged,
    RasmRhinoEventKindDisplayUpdateBegin,
    RasmRhinoEventKindDisplayUpdateEnded,
    RasmRhinoEventKindUndoRedoBegin,
    RasmRhinoEventKindUserDataTransformed,
    RasmRhinoEventKindSelectionChanged,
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
    RasmRhinoEventKindTextureMappingTable,
    RasmRhinoEventKindModifyObjectTextureMapping,
    RasmRhinoEventKindCustomRenderMeshesChanged,
    RasmRhinoEventKindDecalAdded,
    RasmRhinoEventKindDecalDeleted,
    RasmRhinoEventKindDecalModified,
    RasmRhinoEventKindAsynchronousBakingCompleted,
    RasmRhinoEventKindPostEffectParamChanged,
    RasmRhinoEventKindDecalUserDataTransformed,
    RasmRhinoEventKindRenderWindowChannel,
    RasmRhinoEventKindRenderWindowSessionState,
    RasmRhinoEventKindRenderWindowPostEffectProgress,
    RasmRhinoEventKindRenderWindowHistogram,
    RasmRhinoEventKindRenderWindowPostEffectOnOff,
} RasmRhinoEventKind;

typedef enum RasmRhinoHeadlessFlagBits {
    RasmRhinoHeadlessFlagBitsDocuments = 1U << 0U,
    RasmRhinoHeadlessFlagBitsApplication = 1U << 1U,
} RasmRhinoHeadlessFlagBits;

typedef uint32_t RasmRhinoHeadlessFlags;

typedef enum RasmRhinoAliasEvent {
    RasmRhinoAliasEventAdded,
    RasmRhinoAliasEventDeleted,
    RasmRhinoAliasEventUndeleted,
    RasmRhinoAliasEventModified,
    RasmRhinoAliasEventSorted,
    RasmRhinoAliasEventCurrent,
} RasmRhinoAliasEvent;

typedef enum RasmRhinoRenderingInfo {
    RasmRhinoRenderingInfoDithering,
    RasmRhinoRenderingInfoCustomReflectiveEnvironment,
    RasmRhinoRenderingInfoRhinoSettings,
    RasmRhinoRenderingInfoRenderChannels,
    RasmRhinoRenderingInfoSafeFrame,
    RasmRhinoRenderingInfoGroundPlane,
    RasmRhinoRenderingInfoSkylight,
    RasmRhinoRenderingInfoSun,
    RasmRhinoRenderingInfoBackgroundEnvironment,
    RasmRhinoRenderingInfoCustomSkylightEnvironment,
    RasmRhinoRenderingInfoGammaLinearWorkflow,
    RasmRhinoRenderingInfoPostEffects,
} RasmRhinoRenderingInfo;

typedef enum RasmRhinoRenderMeshChange {
    RasmRhinoRenderMeshChangeSingleObject,
    RasmRhinoRenderMeshChangeWholeDocument,
    RasmRhinoRenderMeshChangeDocumentRenderMeshes,
} RasmRhinoRenderMeshChange;

typedef enum RasmRhinoContentKind {
    RasmRhinoContentKindUnset,
    RasmRhinoContentKindMaterial,
    RasmRhinoContentKindEnvironment,
    RasmRhinoContentKindTexture,
} RasmRhinoContentKind;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct RasmRhinoEvent {
    RasmRhinoXform xform;
    const RasmRhinoUuid* _Nullable ids;
    const uint32_t* _Nullable numbers;
    const uint16_t* _Nullable text;
    int32_t* _Nullable layers;
    size_t id_count;
    size_t number_count;
    size_t text_count;
    size_t layer_count;
    RasmRhinoUuid id;
    uint32_t document;
    uint32_t value;
    int32_t index;
    RasmRhinoEventKind kind;
    uint8_t flag;
} RasmRhinoEvent;

typedef struct RasmRhinoEventWatcherCallbacks {
    RasmRhinoStatus (*_Nonnull on)(void* _Nonnull context, const RasmRhinoEvent* _Nonnull event);
    void (*_Nonnull released)(void* _Nonnull context);
    void* _Nonnull context;
} RasmRhinoEventWatcherCallbacks;

// --- [OPERATIONS] ----------------------------------------------------------------------

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_events_watcher_register(
    RasmRhinoSession* _Nonnull session, RasmRhinoEventKind kind, RasmRhinoHeadlessFlags headless, RasmRhinoUuid subject, RasmRhinoEventWatcherCallbacks callbacks, RasmRhinoHandle* _Nonnull handle);

#ifdef __cplusplus
}
#endif
