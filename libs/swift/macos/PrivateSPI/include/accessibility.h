#pragma once

#include <CoreFoundation/CFBase.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ELEMENTS]

[[gnu::nothrow]] int32_t rasm_ax_window_id_get(CFTypeRef element, uint32_t* out_window_id);
[[gnu::nothrow]] int32_t rasm_ax_actual_pid_get(CFTypeRef element, int32_t* out_pid);
[[gnu::nothrow]] uint32_t rasm_ax_menu_item_modifier_function_get();

// --- [ATTRIBUTES]

[[gnu::nothrow]] CFStringRef rasm_ax_attribute_content_size_get() CF_RETURNS_NOT_RETAINED;
[[gnu::nothrow]] CFStringRef rasm_ax_attribute_enhanced_user_interface_get() CF_RETURNS_NOT_RETAINED;
[[gnu::nothrow]] CFStringRef rasm_ax_attribute_full_screen_get() CF_RETURNS_NOT_RETAINED;
[[gnu::nothrow]] CFStringRef rasm_ax_attribute_preferred_language_get() CF_RETURNS_NOT_RETAINED;
[[gnu::nothrow]] CFStringRef rasm_ax_attribute_sections_get() CF_RETURNS_NOT_RETAINED;
[[gnu::nothrow]] CFStringRef rasm_ax_attribute_supports_event_processed_notification_get() CF_RETURNS_NOT_RETAINED;
[[gnu::nothrow]] CFStringRef rasm_ax_attribute_supports_main_thread_idle_notification_get() CF_RETURNS_NOT_RETAINED;
[[gnu::nothrow]] CFStringRef rasm_ax_attribute_user_input_labels_get() CF_RETURNS_NOT_RETAINED;

// --- [PARAMETERIZED_ATTRIBUTES]

[[gnu::nothrow]] CFStringRef rasm_ax_parameterized_attribute_scroll_to_show_descendant_get() CF_RETURNS_NOT_RETAINED;

// --- [SUBROLES]

[[gnu::nothrow]] CFStringRef rasm_ax_subrole_segment_get() CF_RETURNS_NOT_RETAINED;

// --- [NOTIFICATIONS]

[[gnu::nothrow]] CFStringRef rasm_ax_notification_event_processed_get() CF_RETURNS_NOT_RETAINED;
[[gnu::nothrow]] CFStringRef rasm_ax_notification_focused_tab_changed_get() CF_RETURNS_NOT_RETAINED;
[[gnu::nothrow]] CFStringRef rasm_ax_notification_main_thread_idle_get() CF_RETURNS_NOT_RETAINED;
[[gnu::nothrow]] CFStringRef rasm_ax_notification_remote_application_elements_added_get() CF_RETURNS_NOT_RETAINED;
[[gnu::nothrow]] CFStringRef rasm_ax_notification_remote_application_elements_removed_get() CF_RETURNS_NOT_RETAINED;

// --- [USER_INFO_KEYS]

[[gnu::nothrow]] CFStringRef rasm_ax_user_info_key_event_source_process_id_get() CF_RETURNS_NOT_RETAINED;
[[gnu::nothrow]] CFStringRef rasm_ax_user_info_key_event_source_state_id_get() CF_RETURNS_NOT_RETAINED;
[[gnu::nothrow]] CFStringRef rasm_ax_user_info_key_event_source_user_data_get() CF_RETURNS_NOT_RETAINED;
[[gnu::nothrow]] CFStringRef rasm_ax_user_info_key_remote_application_elements_get() CF_RETURNS_NOT_RETAINED;

// --- [SECTION_KEYS]

[[gnu::nothrow]] CFStringRef rasm_ax_section_key_description_get() CF_RETURNS_NOT_RETAINED;
[[gnu::nothrow]] CFStringRef rasm_ax_section_key_object_get() CF_RETURNS_NOT_RETAINED;

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
