#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "rhino/buffers.h"
#include "rhino/errors.h"
#include "rhino/event_kinds.h"
#include "rhino/identities.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

// --- [EVENTS]

typedef enum rhino_alias_change : uint32_t {
    rhino_alias_change_added,
    rhino_alias_change_deleted,
    rhino_alias_change_undeleted,
    rhino_alias_change_modified,
    rhino_alias_change_sorted,
    rhino_alias_change_current
} rhino_alias_change;

typedef enum rhino_render_mesh_change : uint32_t {
    rhino_render_mesh_change_single_object,
    rhino_render_mesh_change_whole_document,
    rhino_render_mesh_change_document_render_meshes
} rhino_render_mesh_change;

typedef struct rhino_object_revision {
    rhino_uuid id;
    uint32_t serial;
} rhino_object_revision;

typedef struct rhino_object_event {
    rhino_object_revision object;
    rhino_object_revision previous;
    uint32_t mesh_type;
    rhino_render_mesh_change render_meshes;
    uint32_t decal;
    uint32_t previous_decal;
} rhino_object_event;

typedef struct rhino_selection_event {
    const rhino_object_revision* _Nullable selected;
    const rhino_object_revision* _Nullable deselected;
    size_t selected_count;
    size_t deselected_count;
    int32_t cleared;
    uint32_t reserved;
} rhino_selection_event;

typedef struct rhino_layer_deletion_event {
    int32_t* _Nullable layers;
    size_t count;
    bool quiet;
    uint8_t reserved[7];
} rhino_layer_deletion_event;

typedef struct rhino_alias_event {
    rhino_text previous_alias;
    rhino_text previous_macro;
    rhino_alias_change change;
    int32_t index;
    bool previous_instant;
    uint8_t reserved[7];
} rhino_alias_event;

typedef struct rhino_document_event {
    uint32_t previous;
    rhino_rendering_info setting;
    bool merge;
    uint8_t reserved[3];
} rhino_document_event;

typedef struct rhino_content_event {
    rhino_uuid content;
    rhino_uuid content_type;
    rhino_uuid group;
    rhino_uuid previous_group;
    rhino_text before;
    rhino_text after;
    rhino_content_text text;
    rhino_content_kind kind;
    bool entering;
    uint8_t reserved[7];
} rhino_content_event;

typedef struct rhino_contents_event {
    rhino_uuid editor;
    const rhino_uuid* _Nullable contents;
    const rhino_uuid* _Nullable editable;
    const rhino_uuid* _Nullable excluded_engines;
    size_t content_count;
    size_t editable_count;
    size_t excluded_engine_count;
    bool name_loaded;
    uint8_t reserved[7];
} rhino_contents_event;

typedef struct rhino_render_event {
    rhino_uuid session;
    rhino_uuid clone;
    bool succeeded;
    bool busy;
    uint8_t reserved[2];
} rhino_render_event;

typedef struct rhino_toolbar_event {
    rhino_uuid file;
    rhino_uuid macro;
} rhino_toolbar_event;

typedef enum rhino_event_data_kind : uint32_t {
    rhino_event_data_kind_none,
    rhino_event_data_kind_object,
    rhino_event_data_kind_selection,
    rhino_event_data_kind_layer_deletion,
    rhino_event_data_kind_alias,
    rhino_event_data_kind_document,
    rhino_event_data_kind_content,
    rhino_event_data_kind_contents,
    rhino_event_data_kind_render,
    rhino_event_data_kind_toolbar,
    rhino_event_data_kind_id
} rhino_event_data_kind;

typedef union rhino_event_data {
    rhino_object_event object;
    rhino_selection_event selection;
    rhino_layer_deletion_event layer_deletion;
    rhino_alias_event alias;
    rhino_document_event document;
    rhino_content_event content;
    rhino_contents_event contents;
    rhino_render_event render;
    rhino_toolbar_event toolbar;
    rhino_uuid id;
} rhino_event_data;

typedef struct rhino_event {
    rhino_event_flags kind;
    uint32_t document;
    rhino_event_data_kind data_kind;
    rhino_event_data data;
} rhino_event;

// --- [WATCHES]

typedef enum __attribute__((flag_enum)) rhino_headless_flags : uint32_t {
    rhino_headless_flags_none = 0U,
    rhino_headless_flags_documents = 1U << 0U,
    rhino_headless_flags_application = 1U << 1U
} rhino_headless_flags;

typedef enum rhino_event_delivery : uint32_t { rhino_event_delivery_posted, rhino_event_delivery_main_thread, rhino_event_delivery_any_thread } rhino_event_delivery;

typedef struct rhino_watch {
    rhino_event_flags kinds;
    rhino_uuid subject;
    uint32_t document;
    rhino_headless_flags headless;
    rhino_event_delivery delivery;
    uint32_t reserved;
} rhino_watch;

typedef struct rhino_watch_callbacks {
    rhino_status (*on)(void* context, const rhino_event* event);
    void (*_Nullable released)(void* context);
    void* context;
} rhino_watch_callbacks;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rhino_status rhino_main_loop_hold_add(rhino_session* session, rhino_handle* handle);

[[gnu::nothrow]] rhino_status rhino_watch_register(rhino_session* session, const rhino_watch* watch, rhino_watch_callbacks callbacks, rhino_handle* handle);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
