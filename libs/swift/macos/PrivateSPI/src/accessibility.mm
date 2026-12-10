#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include "accessibility.h"

#include <CoreFoundation/CFBase.h>
#import <Foundation/NSString.h>

#include <cstdint>

#include "boundary.hpp"

// --- [CONSTANTS] -----------------------------------------------------------------------

namespace {

constexpr std::int32_t k_ax_cannot_complete{-25204};

}

extern "C" {

[[gnu::nothrow]] std::int32_t rasm_raw_ax_window_id_get(CFTypeRef element, std::uint32_t* out_window_id) __asm__("__AXUIElementGetWindow") __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_ax_actual_pid_get(CFTypeRef element, std::int32_t* out_pid) __asm__("__AXUIElementGetActualPid") __attribute__((weak_import));

extern NSString* const rasm_raw_ns_accessibility_content_size_attribute __asm__("_NSAccessibilityContentSizeAttribute");
extern NSString* const rasm_raw_ns_accessibility_enhanced_user_interface_attribute __asm__("_NSAccessibilityEnhancedUserInterfaceAttribute");
extern NSString* const rasm_raw_ns_accessibility_full_screen_attribute __asm__("_NSAccessibilityFullScreenAttribute");
extern NSString* const rasm_raw_ns_accessibility_preferred_language_attribute __asm__("_NSAccessibilityPreferredLanguageAttribute");
extern NSString* const rasm_raw_ns_accessibility_sections_attribute __asm__("_NSAccessibilitySectionsAttribute");
extern NSString* const rasm_raw_ns_accessibility_supports_event_processed_notification_attribute __asm__("_NSAccessibilitySupportsEventProcessedNotificationAttribute");
extern NSString* const rasm_raw_ns_accessibility_supports_main_thread_idle_notification_attribute __asm__("_NSAccessibilitySupportsMainThreadIdleNotificationAttribute");
extern NSString* const rasm_raw_ns_accessibility_user_input_labels_attribute __asm__("_NSAccessibilityUserInputLabelsAttribute");
extern NSString* const rasm_raw_ns_accessibility_scroll_to_show_descendant_parameterized_attribute_action __asm__("_NSAccessibilityScrollToShowDescendantParameterizedAttributeAction");
extern NSString* const rasm_raw_ns_accessibility_segment_subrole __asm__("_NSAccessibilitySegmentSubrole");
extern NSString* const rasm_raw_ns_accessibility_event_processed_notification __asm__("_NSAccessibilityEventProcessedNotification");
extern NSString* const rasm_raw_ns_accessibility_focused_tab_changed_notification __asm__("_NSAccessibilityFocusedTabChangedNotification");
extern NSString* const rasm_raw_ns_accessibility_main_thread_idle_notification __asm__("_NSAccessibilityMainThreadIdleNotification");
extern NSString* const rasm_raw_ns_accessibility_remote_application_elements_added_notification __asm__("_NSAccessibilityRemoteApplicationElementsAddedNotification");
extern NSString* const rasm_raw_ns_accessibility_remote_application_elements_removed_notification __asm__("_NSAccessibilityRemoteApplicationElementsRemovedNotification");
extern NSString* const rasm_raw_ns_accessibility_event_source_process_id_key __asm__("_NSAccessibilityEventSourceProcessIDKey");
extern NSString* const rasm_raw_ns_accessibility_event_source_state_id_key __asm__("_NSAccessibilityEventSourceStateIDKey");
extern NSString* const rasm_raw_ns_accessibility_event_source_user_data_key __asm__("_NSAccessibilityEventSourceUserDataKey");
extern NSString* const rasm_raw_ns_accessibility_remote_application_elements_key __asm__("_NSAccessibilityRemoteApplicationElementsKey");
extern NSString* const rasm_raw_ns_accessibility_section_description_key __asm__("_NSAccessibilitySectionDescriptionKey");
extern NSString* const rasm_raw_ns_accessibility_section_object_key __asm__("_NSAccessibilitySectionObjectKey");
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extern "C" std::int32_t rasm_ax_window_id_get(const CFTypeRef element, std::uint32_t* const out_window_id) noexcept {
    return rasm::private_spi::contain(k_ax_cannot_complete, [&] {
        *out_window_id = 0U;
        return &rasm_raw_ax_window_id_get != nullptr ? rasm_raw_ax_window_id_get(element, out_window_id) : k_ax_cannot_complete;
    });
}

extern "C" std::int32_t rasm_ax_actual_pid_get(const CFTypeRef element, std::int32_t* const out_pid) noexcept {
    return rasm::private_spi::contain(k_ax_cannot_complete, [&] {
        *out_pid = 0;
        return &rasm_raw_ax_actual_pid_get != nullptr ? rasm_raw_ax_actual_pid_get(element, out_pid) : k_ax_cannot_complete;
    });
}

extern "C" std::uint32_t rasm_ax_menu_item_modifier_function_get() noexcept { return 1U << 4U; }

extern "C" CFStringRef rasm_ax_attribute_content_size_get() noexcept { return (__bridge CFStringRef)rasm_raw_ns_accessibility_content_size_attribute; }

extern "C" CFStringRef rasm_ax_attribute_enhanced_user_interface_get() noexcept { return (__bridge CFStringRef)rasm_raw_ns_accessibility_enhanced_user_interface_attribute; }

extern "C" CFStringRef rasm_ax_attribute_full_screen_get() noexcept { return (__bridge CFStringRef)rasm_raw_ns_accessibility_full_screen_attribute; }

extern "C" CFStringRef rasm_ax_attribute_preferred_language_get() noexcept { return (__bridge CFStringRef)rasm_raw_ns_accessibility_preferred_language_attribute; }

extern "C" CFStringRef rasm_ax_attribute_sections_get() noexcept { return (__bridge CFStringRef)rasm_raw_ns_accessibility_sections_attribute; }

extern "C" CFStringRef rasm_ax_attribute_supports_event_processed_notification_get() noexcept {
    return (__bridge CFStringRef)rasm_raw_ns_accessibility_supports_event_processed_notification_attribute;
}

extern "C" CFStringRef rasm_ax_attribute_supports_main_thread_idle_notification_get() noexcept {
    return (__bridge CFStringRef)rasm_raw_ns_accessibility_supports_main_thread_idle_notification_attribute;
}

extern "C" CFStringRef rasm_ax_attribute_user_input_labels_get() noexcept { return (__bridge CFStringRef)rasm_raw_ns_accessibility_user_input_labels_attribute; }

extern "C" CFStringRef rasm_ax_parameterized_attribute_scroll_to_show_descendant_get() noexcept {
    return (__bridge CFStringRef)rasm_raw_ns_accessibility_scroll_to_show_descendant_parameterized_attribute_action;
}

extern "C" CFStringRef rasm_ax_subrole_segment_get() noexcept { return (__bridge CFStringRef)rasm_raw_ns_accessibility_segment_subrole; }

extern "C" CFStringRef rasm_ax_notification_event_processed_get() noexcept { return (__bridge CFStringRef)rasm_raw_ns_accessibility_event_processed_notification; }

extern "C" CFStringRef rasm_ax_notification_focused_tab_changed_get() noexcept { return (__bridge CFStringRef)rasm_raw_ns_accessibility_focused_tab_changed_notification; }

extern "C" CFStringRef rasm_ax_notification_main_thread_idle_get() noexcept { return (__bridge CFStringRef)rasm_raw_ns_accessibility_main_thread_idle_notification; }

extern "C" CFStringRef rasm_ax_notification_remote_application_elements_added_get() noexcept { return (__bridge CFStringRef)rasm_raw_ns_accessibility_remote_application_elements_added_notification; }

extern "C" CFStringRef rasm_ax_notification_remote_application_elements_removed_get() noexcept {
    return (__bridge CFStringRef)rasm_raw_ns_accessibility_remote_application_elements_removed_notification;
}

extern "C" CFStringRef rasm_ax_user_info_key_event_source_process_id_get() noexcept { return (__bridge CFStringRef)rasm_raw_ns_accessibility_event_source_process_id_key; }

extern "C" CFStringRef rasm_ax_user_info_key_event_source_state_id_get() noexcept { return (__bridge CFStringRef)rasm_raw_ns_accessibility_event_source_state_id_key; }

extern "C" CFStringRef rasm_ax_user_info_key_event_source_user_data_get() noexcept { return (__bridge CFStringRef)rasm_raw_ns_accessibility_event_source_user_data_key; }

extern "C" CFStringRef rasm_ax_user_info_key_remote_application_elements_get() noexcept { return (__bridge CFStringRef)rasm_raw_ns_accessibility_remote_application_elements_key; }

extern "C" CFStringRef rasm_ax_section_key_description_get() noexcept { return (__bridge CFStringRef)rasm_raw_ns_accessibility_section_description_key; }

extern "C" CFStringRef rasm_ax_section_key_object_get() noexcept { return (__bridge CFStringRef)rasm_raw_ns_accessibility_section_object_key; }
