#pragma once

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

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
    rhino_event_flags_render_window_cloned = 1ULL << 46U,
    rhino_event_flags_clear_object_selection = 1ULL << 47U,
    rhino_event_flags_after_post_read_view_update = 1ULL << 48U,
    rhino_event_flags_document_closing = 1ULL << 49U
} rhino_event_flags;

typedef enum rhino_alias_change : uint32_t {
    rhino_alias_change_added,
    rhino_alias_change_deleted,
    rhino_alias_change_undeleted,
    rhino_alias_change_modified,
    rhino_alias_change_sorted,
    rhino_alias_change_current
} rhino_alias_change;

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
