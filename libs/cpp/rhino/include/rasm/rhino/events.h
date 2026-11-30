#pragma once

#include <rasm/rhino/scripting.h>

#ifdef __cplusplus
extern "C" {
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum RasmRhinoEventKind {
    RasmRhinoEventKindUpdateObjectMesh,
    RasmRhinoEventKindDeleteLayerCheck,
    RasmRhinoEventKindAliasTable,
    RasmRhinoEventKindRenderingSettingsChanged,
    RasmRhinoEventKindPostEffectSettingsChanged,
    RasmRhinoEventKindDisplayUpdateBegin,
    RasmRhinoEventKindDisplayUpdateEnded,
    RasmRhinoEventKindContentNotesChanging,
    RasmRhinoEventKindContentNotesChanged,
    RasmRhinoEventKindContentTagsChanging,
    RasmRhinoEventKindContentTagsChanged,
    RasmRhinoEventKindRenderingFinished,
    RasmRhinoEventKindRenderEngineStateChanged,
    RasmRhinoEventKindModifyObjectTextureMapping,
    RasmRhinoEventKindDecalAdded,
    RasmRhinoEventKindDecalDeleted,
    RasmRhinoEventKindDecalModified,
    RasmRhinoEventKindDisplayModeSettingsChanged,
    RasmRhinoEventKindBeforePostReadViewUpdate,
} RasmRhinoEventKind;

typedef enum RasmRhinoHeadless {
    RasmRhinoHeadlessNone,
    RasmRhinoHeadlessDocuments,
    RasmRhinoHeadlessApplication,
    RasmRhinoHeadlessDocumentsAndApplication,
} RasmRhinoHeadless;

typedef enum RasmRhinoMeshType {
    RasmRhinoMeshTypeDefault,
    RasmRhinoMeshTypeRender,
    RasmRhinoMeshTypeAnalysis,
    RasmRhinoMeshTypePreview,
    RasmRhinoMeshTypeAny,
} RasmRhinoMeshType;

typedef enum RasmRhinoLayerDeletion {
    RasmRhinoLayerDeletionNone,
    RasmRhinoLayerDeletionAll,
    RasmRhinoLayerDeletionListed,
} RasmRhinoLayerDeletion;

typedef enum RasmRhinoPrompt {
    RasmRhinoPromptQuiet,
    RasmRhinoPromptAllowed,
} RasmRhinoPrompt;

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

typedef enum RasmRhinoRenderResult {
    RasmRhinoRenderResultCompleted,
    RasmRhinoRenderResultFailed,
} RasmRhinoRenderResult;

typedef enum RasmRhinoRenderEngineState {
    RasmRhinoRenderEngineStateIdle,
    RasmRhinoRenderEngineStateBusy,
} RasmRhinoRenderEngineState;

typedef enum RasmRhinoFileRead {
    RasmRhinoFileReadOpen,
    RasmRhinoFileReadMerge,
} RasmRhinoFileRead;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct RasmRhinoEventWatcherHandle {
    RasmRhinoHandle handle;
} RasmRhinoEventWatcherHandle;

typedef struct RasmRhinoContinuousMainLoopHandle {
    RasmRhinoHandle handle;
} RasmRhinoContinuousMainLoopHandle;

typedef struct RasmRhinoUpdateObjectMesh {
    RasmRhinoObject object;
    RasmRhinoMeshType mesh_type;
} RasmRhinoUpdateObjectMesh;

typedef struct RasmRhinoDeleteLayerCheck {
    int32_t* _Nonnull layer_index_list;
    size_t count;
    RasmRhinoLayerDeletion* _Nonnull answer;
    uint32_t document;
    RasmRhinoPrompt prompt;
} RasmRhinoDeleteLayerCheck;

typedef struct RasmRhinoAliasTable {
    const void* _Nullable old_alias;
    const void* _Nullable old_macro;
    RasmRhinoAliasEvent event;
    int32_t alias_index;
} RasmRhinoAliasTable;

typedef struct RasmRhinoRenderingSettings {
    uint32_t document;
    RasmRhinoRenderingInfo info;
} RasmRhinoRenderingSettings;

typedef struct RasmRhinoContent {
    uint32_t document;
    RasmRhinoUuid id;
} RasmRhinoContent;

typedef struct RasmRhinoRenderingFinished {
    RasmRhinoUuid render_session;
    uint32_t document;
    RasmRhinoRenderResult result;
} RasmRhinoRenderingFinished;

typedef struct RasmRhinoDecal {
    RasmRhinoObject object;
    uint32_t decal_crc;
    uint32_t old_decal_crc;
} RasmRhinoDecal;

typedef struct RasmRhinoPostReadViewUpdate {
    uint32_t document;
    RasmRhinoFileRead read;
} RasmRhinoPostReadViewUpdate;

typedef union RasmRhinoEventInput {
    RasmRhinoUpdateObjectMesh update_object_mesh;
    RasmRhinoDeleteLayerCheck delete_layer_check;
    RasmRhinoAliasTable alias_table;
    RasmRhinoRenderingSettings rendering_settings;
    uint32_t document;
    RasmRhinoContent content;
    RasmRhinoRenderingFinished rendering_finished;
    RasmRhinoRenderEngineState render_engine_state;
    RasmRhinoObject object;
    RasmRhinoDecal decal;
    RasmRhinoUuid display_mode;
    RasmRhinoPostReadViewUpdate post_read_view_update;
} RasmRhinoEventInput;

typedef struct RasmRhinoEvent {
    RasmRhinoEventKind kind;
    RasmRhinoEventInput input;
} RasmRhinoEvent;

typedef struct RasmRhinoEventWatcherCallbacks {
    RasmRhinoStatus (*_Nonnull on)(void* _Nonnull context, const RasmRhinoEvent* _Nonnull event);
    void (*_Nonnull released)(void* _Nonnull context);
    void* _Nonnull context;
} RasmRhinoEventWatcherCallbacks;

// --- [OPERATIONS] ----------------------------------------------------------------------

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_events_watcher_register(
    RasmRhinoSession* _Nonnull session, RasmRhinoEventKind kind, RasmRhinoHeadless headless, RasmRhinoEventWatcherCallbacks callbacks, RasmRhinoEventWatcherHandle* _Nonnull watcher);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_events_watcher_unregister(RasmRhinoSession* _Nonnull session, RasmRhinoEventWatcherHandle watcher);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_events_continuous_main_loop_enable(RasmRhinoSession* _Nonnull session, RasmRhinoContinuousMainLoopHandle* _Nonnull loop);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_events_continuous_main_loop_disable(RasmRhinoSession* _Nonnull session, RasmRhinoContinuousMainLoopHandle loop);

#ifdef __cplusplus
}
#endif
