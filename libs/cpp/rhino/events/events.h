#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/core/runtime.h"

RASM_RHINO_BEGIN

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum rasm_rhino_event_kind : uint32_t {
    rasm_rhino_event_kind_update_object_mesh,
    rasm_rhino_event_kind_delete_layer_check,
    rasm_rhino_event_kind_alias_table,
    rasm_rhino_event_kind_object_replaced,
    rasm_rhino_event_kind_change_object_select_state,
    rasm_rhino_event_kind_display_mode_written,
    rasm_rhino_event_kind_before_post_read_view_update,
    rasm_rhino_event_kind_modeless_user_interface_doc_changed,
    rasm_rhino_event_kind_target_doc_changed,
    rasm_rhino_event_kind_ui_file_open,
    rasm_rhino_event_kind_ui_file_closed,
    rasm_rhino_event_kind_ui_file_macro_new,
    rasm_rhino_event_kind_ui_file_macro_delete,
    rasm_rhino_event_kind_ui_file_macro_modified,
    rasm_rhino_event_kind_lazy_timer,
    rasm_rhino_event_kind_rendering_settings_changed,
    rasm_rhino_event_kind_display_update_begin,
    rasm_rhino_event_kind_display_update_ended,
    rasm_rhino_event_kind_user_data_transformed,
    rasm_rhino_event_kind_content_text_changed,
    rasm_rhino_event_kind_content_selection,
    rasm_rhino_event_kind_content_auto_deletion,
    rasm_rhino_event_kind_content_added_by_user,
    rasm_rhino_event_kind_content_filter_changed,
    rasm_rhino_event_kind_content_blossom_begin,
    rasm_rhino_event_kind_content_blossom_end,
    rasm_rhino_event_kind_content_group_id_changed,
    rasm_rhino_event_kind_factory_added,
    rasm_rhino_event_kind_all_factories_added,
    rasm_rhino_event_kind_factory_deleting,
    rasm_rhino_event_kind_factory_deleted,
    rasm_rhino_event_kind_rhino_settings_changed,
    rasm_rhino_event_kind_rendering_finished,
    rasm_rhino_event_kind_render_engine_state_changed,
    rasm_rhino_event_kind_custom_render_meshes_changed,
    rasm_rhino_event_kind_decal_changed,
    rasm_rhino_event_kind_asynchronous_baking_completed,
    rasm_rhino_event_kind_post_effect_param_changed,
    rasm_rhino_event_kind_post_effect_settings_changed,
    rasm_rhino_event_kind_object_texture_mapping_changed,
    rasm_rhino_event_kind_texture_mapping_table_changed,
    rasm_rhino_event_kind_render_window_channel,
    rasm_rhino_event_kind_render_window_session_state,
    rasm_rhino_event_kind_render_window_post_effect_progress,
    rasm_rhino_event_kind_render_window_histogram,
    rasm_rhino_event_kind_render_window_post_effect_on_off,
} rasm_rhino_event_kind;

typedef enum __attribute__((flag_enum)) rasm_rhino_headless_flags : uint32_t {
    rasm_rhino_headless_flags_none = 0U,
    rasm_rhino_headless_flags_documents = 1U << 0U,
    rasm_rhino_headless_flags_application = 1U << 1U,
} rasm_rhino_headless_flags;

typedef enum rasm_rhino_alias_event : uint32_t {
    rasm_rhino_alias_event_added,
    rasm_rhino_alias_event_deleted,
    rasm_rhino_alias_event_undeleted,
    rasm_rhino_alias_event_modified,
    rasm_rhino_alias_event_sorted,
    rasm_rhino_alias_event_current,
} rasm_rhino_alias_event;

typedef enum rasm_rhino_content_text : uint32_t {
    rasm_rhino_content_text_name,
    rasm_rhino_content_text_notes,
    rasm_rhino_content_text_tags,
} rasm_rhino_content_text;

typedef enum rasm_rhino_rendering_info : uint32_t {
    rasm_rhino_rendering_info_dithering,
    rasm_rhino_rendering_info_custom_reflective_environment,
    rasm_rhino_rendering_info_rhino_settings,
    rasm_rhino_rendering_info_render_channels,
    rasm_rhino_rendering_info_safe_frame,
    rasm_rhino_rendering_info_ground_plane,
    rasm_rhino_rendering_info_skylight,
    rasm_rhino_rendering_info_sun,
    rasm_rhino_rendering_info_background_environment,
    rasm_rhino_rendering_info_custom_skylight_environment,
    rasm_rhino_rendering_info_gamma_linear_workflow,
    rasm_rhino_rendering_info_post_effects,
} rasm_rhino_rendering_info;

typedef enum rasm_rhino_render_mesh_change : uint32_t {
    rasm_rhino_render_mesh_change_single_object,
    rasm_rhino_render_mesh_change_whole_document,
    rasm_rhino_render_mesh_change_document_render_meshes,
} rasm_rhino_render_mesh_change;

typedef enum rasm_rhino_content_kind : uint32_t {
    rasm_rhino_content_kind_unset = 0U,
    rasm_rhino_content_kind_material = 1U << 0U,
    rasm_rhino_content_kind_environment = 1U << 1U,
    rasm_rhino_content_kind_texture = 1U << 2U,
} rasm_rhino_content_kind;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_event {
    const rasm_rhino_uuid* _Nullable ids;
    const uint32_t* _Nullable numbers;
    const uint16_t* _Nullable text;
    int32_t* _Nullable layers;
    size_t id_count;
    size_t number_count;
    size_t text_count;
    size_t layer_count;
    size_t split;
    rasm_rhino_uuid id;
    rasm_rhino_event_kind kind;
    uint32_t document;
    uint32_t serial;
    uint32_t value;
    uint32_t previous;
    int32_t index;
    bool flag;
    uint8_t reserved[7];
} rasm_rhino_event;

typedef struct rasm_rhino_event_watcher_callbacks {
    rasm_rhino_status (*on)(void* context, const rasm_rhino_event* event);
    void (*released)(void* context);
    void* context;
    bool observe_inline;
    uint8_t reserved[7];
} rasm_rhino_event_watcher_callbacks;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_events_watcher_register(
    rasm_rhino_session* session, uint64_t kinds, rasm_rhino_headless_flags headless, rasm_rhino_uuid subject, rasm_rhino_event_watcher_callbacks callbacks, rasm_rhino_handle* handle);

RASM_RHINO_END
