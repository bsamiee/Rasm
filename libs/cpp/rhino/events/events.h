#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "rhino/values/buffers.h"
#include "rhino/values/errors.h"
#include "rhino/values/identities.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum rhino_event_kind : uint32_t {
    rhino_event_kind_update_object_mesh,
    rhino_event_kind_delete_layer_check,
    rhino_event_kind_alias_table,
    rhino_event_kind_object_replaced,
    rhino_event_kind_change_object_select_state,
    rhino_event_kind_display_mode_written,
    rhino_event_kind_before_post_read_view_update,
    rhino_event_kind_modeless_user_interface_doc_changed,
    rhino_event_kind_target_doc_changed,
    rhino_event_kind_ui_file_open,
    rhino_event_kind_ui_file_closed,
    rhino_event_kind_ui_file_macro_new,
    rhino_event_kind_ui_file_macro_delete,
    rhino_event_kind_ui_file_macro_modified,
    rhino_event_kind_lazy_timer,
    rhino_event_kind_rendering_settings_changed,
    rhino_event_kind_display_update_begin,
    rhino_event_kind_display_update_ended,
    rhino_event_kind_user_data_transformed,
    rhino_event_kind_content_text_changed,
    rhino_event_kind_content_selection,
    rhino_event_kind_content_auto_deletion,
    rhino_event_kind_content_added_by_user,
    rhino_event_kind_content_filter_changed,
    rhino_event_kind_content_blossom_begin,
    rhino_event_kind_content_blossom_end,
    rhino_event_kind_content_group_id_changed,
    rhino_event_kind_factory_added,
    rhino_event_kind_all_factories_added,
    rhino_event_kind_factory_deleting,
    rhino_event_kind_factory_deleted,
    rhino_event_kind_rhino_settings_changed,
    rhino_event_kind_rendering_finished,
    rhino_event_kind_render_engine_state_changed,
    rhino_event_kind_custom_render_meshes_changed,
    rhino_event_kind_decal_changed,
    rhino_event_kind_asynchronous_baking_completed,
    rhino_event_kind_post_effect_param_changed,
    rhino_event_kind_post_effect_settings_changed,
    rhino_event_kind_object_texture_mapping_changed,
    rhino_event_kind_texture_mapping_table_changed,
    rhino_event_kind_render_window_channel,
    rhino_event_kind_render_window_session_state,
    rhino_event_kind_render_window_post_effect_progress,
    rhino_event_kind_render_window_histogram,
    rhino_event_kind_render_window_post_effect_on_off,
    rhino_event_kind_render_window_cloned,
    rhino_event_kind_clear_object_selection,
    rhino_event_kind_after_post_read_view_update,
    rhino_event_kind_document_closing
} rhino_event_kind;

typedef enum __attribute__((flag_enum)) rhino_headless_flags : uint32_t {
    rhino_headless_flags_none = 0U,
    rhino_headless_flags_documents = 1U << 0U,
    rhino_headless_flags_application = 1U << 1U
} rhino_headless_flags;

typedef enum rhino_watch_delivery : uint8_t { rhino_watch_delivery_default, rhino_watch_delivery_posted, rhino_watch_delivery_sdk_phase } rhino_watch_delivery;

typedef enum rhino_alias_event : uint32_t {
    rhino_alias_event_added,
    rhino_alias_event_deleted,
    rhino_alias_event_undeleted,
    rhino_alias_event_modified,
    rhino_alias_event_sorted,
    rhino_alias_event_current
} rhino_alias_event;

typedef enum rhino_content_text : uint32_t { rhino_content_text_name, rhino_content_text_notes, rhino_content_text_tags } rhino_content_text;

typedef enum rhino_rendering_info : uint32_t {
    rhino_rendering_info_dithering,
    rhino_rendering_info_custom_reflective_environment,
    rhino_rendering_info_rhino_settings,
    rhino_rendering_info_background_environment,
    rhino_rendering_info_custom_skylight_environment,
    rhino_rendering_info_gamma_linear_workflow,
    rhino_rendering_info_post_effects,
    rhino_rendering_info_render_channels,
    rhino_rendering_info_safe_frame,
    rhino_rendering_info_ground_plane,
    rhino_rendering_info_skylight,
    rhino_rendering_info_sun
} rhino_rendering_info;

typedef enum rhino_render_mesh_change : uint32_t {
    rhino_render_mesh_change_single_object,
    rhino_render_mesh_change_whole_document,
    rhino_render_mesh_change_document_render_meshes
} rhino_render_mesh_change;

typedef enum rhino_content_kind : uint32_t {
    rhino_content_kind_unset = 0U,
    rhino_content_kind_material = 1U << 0U,
    rhino_content_kind_environment = 1U << 1U,
    rhino_content_kind_texture = 1U << 2U
} rhino_content_kind;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rhino_event {
    const rhino_uuid* _Nullable ids;
    const uint32_t* _Nullable numbers;
    int32_t* _Nullable layers;
    size_t id_count;
    size_t number_count;
    size_t layer_count;
    size_t split;
    rhino_text text;
    rhino_uuid id;
    rhino_event_kind kind;
    uint32_t document;
    uint32_t serial;
    uint32_t value;
    uint32_t previous;
    int32_t index;
    bool flag;
    uint8_t reserved[7];
} rhino_event;

typedef struct rhino_watch {
#ifdef __cplusplus
    uint64_t kinds{};
    rhino_uuid subject{};
    rhino_headless_flags headless{};
    bool answers{};
    rhino_watch_delivery delivery = rhino_watch_delivery_default;
    uint8_t reserved[2]{};
#else
    uint64_t kinds;
    rhino_uuid subject;
    rhino_headless_flags headless;
    bool answers;
    rhino_watch_delivery delivery;
    uint8_t reserved[2];
#endif
} rhino_watch;

typedef struct rhino_watch_callbacks {
    rhino_status (*on)(void* context, const rhino_event* event);
    void (*_Nullable released)(void* context);
    void* context;
} rhino_watch_callbacks;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rhino_status rhino_watch_register(rhino_session* session, const rhino_watch* watch, rhino_watch_callbacks callbacks, rhino_handle* handle);

[[gnu::nothrow]] rhino_status rhino_watch_document_register(rhino_session* session, const rhino_watch* watch, uint32_t document, rhino_watch_callbacks callbacks, rhino_handle* handle);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
