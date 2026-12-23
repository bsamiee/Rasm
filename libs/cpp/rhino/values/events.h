#pragma once

#include <stdint.h>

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

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
