#pragma once

#include "rhino/runtime/runtime.h"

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

typedef enum RasmRhinoHeadlessFlagBits {
    RasmRhinoHeadlessFlagBitsDocuments = 1U << 0U,
    RasmRhinoHeadlessFlagBitsApplication = 1U << 1U,
} RasmRhinoHeadlessFlagBits;

typedef uint32_t RasmRhinoHeadlessFlags;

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
    RasmRhinoRenderingInfoDithering = 2,
    RasmRhinoRenderingInfoCustomReflectiveEnvironment = 7,
    RasmRhinoRenderingInfoRhinoSettings = 8,
    RasmRhinoRenderingInfoRenderChannels = 9,
    RasmRhinoRenderingInfoSafeFrame = 10,
    RasmRhinoRenderingInfoGroundPlane = 11,
    RasmRhinoRenderingInfoSkylight = 12,
    RasmRhinoRenderingInfoSun = 13,
    RasmRhinoRenderingInfoBackgroundEnvironment = 14,
    RasmRhinoRenderingInfoCustomSkylightEnvironment = 15,
    RasmRhinoRenderingInfoGammaLinearWorkflow = 16,
    RasmRhinoRenderingInfoPostEffects = 17,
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

typedef struct RasmRhinoUpdateObjectMesh {
    RasmRhinoObject object;
    RasmRhinoMeshType mesh_type;
} RasmRhinoUpdateObjectMesh;

typedef struct RasmRhinoDeleteLayerCheck {
    const int32_t* _Nullable layer_index_list;
    size_t count;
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

typedef struct RasmRhinoEventAnswer {
    int32_t* _Nullable layer_index_list;
    RasmRhinoLayerDeletion layer_deletion;
} RasmRhinoEventAnswer;

typedef struct RasmRhinoEvent {
    RasmRhinoEventInput input;
    RasmRhinoEventAnswer* _Nonnull answer;
    RasmRhinoEventKind kind;
} RasmRhinoEvent;

typedef struct RasmRhinoEventWatcherCallbacks {
    RasmRhinoStatus (*_Nonnull on)(void* _Nonnull context, const RasmRhinoEvent* _Nonnull event);
    void (*_Nonnull released)(void* _Nonnull context);
    void* _Nonnull context;
} RasmRhinoEventWatcherCallbacks;

// --- [OPERATIONS] ----------------------------------------------------------------------

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_events_watcher_register(
    RasmRhinoSession* _Nonnull session, RasmRhinoEventKind kind, RasmRhinoHeadlessFlags headless, RasmRhinoEventWatcherCallbacks callbacks, RasmRhinoEventWatcherHandle* _Nonnull watcher);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_events_watcher_unregister(RasmRhinoSession* _Nonnull session, RasmRhinoEventWatcherHandle watcher);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_events_continuous_main_loop_enable(void);

__attribute__((nothrow)) void rasm_rhino_events_continuous_main_loop_disable(void);

#ifdef __cplusplus
}
#endif
