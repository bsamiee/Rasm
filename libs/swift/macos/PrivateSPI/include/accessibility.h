#pragma once

#include <CoreFoundation/CFBase.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

enum rasm_ax_symbol : uint32_t {
    rasm_ax_symbol_attribute_content_size = 0U,
    rasm_ax_symbol_attribute_enhanced_user_interface = 1U,
    rasm_ax_symbol_attribute_full_screen = 2U,
    rasm_ax_symbol_attribute_preferred_language = 3U,
    rasm_ax_symbol_attribute_sections = 4U,
    rasm_ax_symbol_attribute_supports_event_processed_notification = 5U,
    rasm_ax_symbol_attribute_supports_main_thread_idle_notification = 6U,
    rasm_ax_symbol_attribute_user_input_labels = 7U,
    rasm_ax_symbol_parameterized_attribute_scroll_to_show_descendant = 8U,
    rasm_ax_symbol_subrole_segment = 9U,
    rasm_ax_symbol_notification_event_processed = 10U,
    rasm_ax_symbol_notification_focused_tab_changed = 11U,
    rasm_ax_symbol_notification_main_thread_idle = 12U,
    rasm_ax_symbol_notification_remote_application_elements_added = 13U,
    rasm_ax_symbol_notification_remote_application_elements_removed = 14U,
    rasm_ax_symbol_user_info_key_event_source_process_id = 15U,
    rasm_ax_symbol_user_info_key_event_source_state_id = 16U,
    rasm_ax_symbol_user_info_key_event_source_user_data = 17U,
    rasm_ax_symbol_user_info_key_remote_application_elements = 18U,
    rasm_ax_symbol_section_key_description = 19U,
    rasm_ax_symbol_section_key_object = 20U,
};

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] int32_t rasm_ax_window_id_get(CFTypeRef element, uint32_t* out_window_id);
[[gnu::nothrow]] int32_t rasm_ax_actual_pid_get(CFTypeRef element, int32_t* out_pid);
[[gnu::nothrow]] uint32_t rasm_ax_menu_item_modifier_function_get();
[[gnu::nothrow]] CFStringRef _Nullable rasm_ax_symbol_get(enum rasm_ax_symbol symbol) CF_RETURNS_NOT_RETAINED;

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
