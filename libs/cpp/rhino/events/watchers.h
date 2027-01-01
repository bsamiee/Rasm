#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "rhino/buffers.h"
#include "rhino/errors.h"
#include "rhino/identities.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

// --- [EVENTS]

typedef enum __attribute__((flag_enum)) rhino_event_flags : uint64_t {
    rhino_event_flags_update_object_mesh = 1ULL << 0U,
    rhino_event_flags_delete_layer_check = 1ULL << 1U,
    rhino_event_flags_alias_table = 1ULL << 2U,
    rhino_event_flags_object_replaced = 1ULL << 3U,
    rhino_event_flags_change_object_select_state = 1ULL << 4U,
    rhino_event_flags_display_mode_written = 1ULL << 5U,
    rhino_event_flags_before_post_read_view_update = 1ULL << 6U,
    rhino_event_flags_modeless_user_interface_doc_changed = 1ULL << 7U,
    rhino_event_flags_target_doc_changed = 1ULL << 8U,
    rhino_event_flags_ui_file_open = 1ULL << 9U,
    rhino_event_flags_ui_file_closed = 1ULL << 10U,
    rhino_event_flags_ui_file_macro_new = 1ULL << 11U,
    rhino_event_flags_ui_file_macro_delete = 1ULL << 12U,
    rhino_event_flags_ui_file_macro_modified = 1ULL << 13U,
    rhino_event_flags_lazy_timer = 1ULL << 14U,
    rhino_event_flags_rendering_settings_changed = 1ULL << 15U,
    rhino_event_flags_display_update_begin = 1ULL << 16U,
    rhino_event_flags_display_update_ended = 1ULL << 17U,
    rhino_event_flags_user_data_transformed = 1ULL << 18U,
    rhino_event_flags_content_text_changed = 1ULL << 19U,
    rhino_event_flags_content_selection = 1ULL << 20U,
    rhino_event_flags_content_auto_deletion = 1ULL << 21U,
    rhino_event_flags_content_added_by_user = 1ULL << 22U,
    rhino_event_flags_content_filter_changed = 1ULL << 23U,
    rhino_event_flags_content_blossom_begin = 1ULL << 24U,
    rhino_event_flags_content_blossom_end = 1ULL << 25U,
    rhino_event_flags_content_group_id_changed = 1ULL << 26U,
    rhino_event_flags_factory_added = 1ULL << 27U,
    rhino_event_flags_all_factories_added = 1ULL << 28U,
    rhino_event_flags_factory_deleting = 1ULL << 29U,
    rhino_event_flags_factory_deleted = 1ULL << 30U,
    rhino_event_flags_rhino_settings_changed = 1ULL << 31U,
    rhino_event_flags_rendering_finished = 1ULL << 32U,
    rhino_event_flags_render_engine_state_changed = 1ULL << 33U,
    rhino_event_flags_custom_render_meshes_changed = 1ULL << 34U,
    rhino_event_flags_decal_changed = 1ULL << 35U,
    rhino_event_flags_asynchronous_baking_completed = 1ULL << 36U,
    rhino_event_flags_post_effect_param_changed = 1ULL << 37U,
    rhino_event_flags_post_effect_settings_changed = 1ULL << 38U,
    rhino_event_flags_object_texture_mapping_changed = 1ULL << 39U,
    rhino_event_flags_texture_mapping_table_changed = 1ULL << 40U,
    rhino_event_flags_render_window_channel = 1ULL << 41U,
    rhino_event_flags_render_window_session_state = 1ULL << 42U,
    rhino_event_flags_render_window_post_effect_progress = 1ULL << 43U,
    rhino_event_flags_render_window_histogram = 1ULL << 44U,
    rhino_event_flags_render_window_post_effect_on_off = 1ULL << 45U,
    rhino_event_flags_modified_changed = 1ULL << 46U,
    rhino_event_flags_clear_object_selection = 1ULL << 47U
} rhino_event_flags;

typedef enum rhino_content_text : uint32_t { rhino_content_text_name, rhino_content_text_notes, rhino_content_text_tags } rhino_content_text;

typedef enum rhino_rendering_info : uint32_t {
    rhino_rendering_info_none = 0,
    rhino_rendering_info_dithering = 2,
    rhino_rendering_info_custom_reflective_environment = 7,
    rhino_rendering_info_rhino_settings = 8,
    rhino_rendering_info_render_channels = 9,
    rhino_rendering_info_safe_frame = 10,
    rhino_rendering_info_ground_plane = 11,
    rhino_rendering_info_skylight = 12,
    rhino_rendering_info_sun = 13,
    rhino_rendering_info_background_environment = 14,
    rhino_rendering_info_custom_skylight_environment = 15,
    rhino_rendering_info_gamma_linear_workflow = 16,
    rhino_rendering_info_post_effects = 17
} rhino_rendering_info;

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
    bool modified;
    uint8_t reserved[2];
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
    rhino_status (*on)(void* _Nullable context, const rhino_event* event);
    void (*_Nullable released)(void* _Nullable context);
    void* _Nullable context;
} rhino_watch_callbacks;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rhino_status rhino_main_loop_hold_add(rhino_session* session, rhino_handle* handle);

[[gnu::nothrow]] rhino_status rhino_watch_register(rhino_session* session, const rhino_watch* watch, rhino_watch_callbacks callbacks, rhino_handle* handle);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
