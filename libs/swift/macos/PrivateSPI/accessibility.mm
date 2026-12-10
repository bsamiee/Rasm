#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include "accessibility.h"

#include <CoreFoundation/CFBase.h>

#include <array>
#include <cstddef>
#include <cstdint>

#include "boundary.hpp"

// --- [CONSTANTS] -----------------------------------------------------------------------

namespace {

constexpr std::int32_t k_ax_cannot_complete{-25204};

}

extern "C" {

[[gnu::nothrow]] std::int32_t rasm_raw_ax_window_id_get(CFTypeRef element, std::uint32_t* out_window_id) __asm__("__AXUIElementGetWindow") __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_ax_actual_pid_get(CFTypeRef element, std::int32_t* out_pid) __asm__("__AXUIElementGetActualPid") __attribute__((weak_import));

extern const CFStringRef rasm_raw_ns_accessibility_content_size_attribute __asm__("_NSAccessibilityContentSizeAttribute") __attribute__((weak_import));
extern const CFStringRef rasm_raw_ns_accessibility_enhanced_user_interface_attribute __asm__("_NSAccessibilityEnhancedUserInterfaceAttribute") __attribute__((weak_import));
extern const CFStringRef rasm_raw_ns_accessibility_full_screen_attribute __asm__("_NSAccessibilityFullScreenAttribute") __attribute__((weak_import));
extern const CFStringRef rasm_raw_ns_accessibility_preferred_language_attribute __asm__("_NSAccessibilityPreferredLanguageAttribute") __attribute__((weak_import));
extern const CFStringRef rasm_raw_ns_accessibility_sections_attribute __asm__("_NSAccessibilitySectionsAttribute") __attribute__((weak_import));
extern const CFStringRef rasm_raw_ns_accessibility_supports_event_processed_notification_attribute __asm__("_NSAccessibilitySupportsEventProcessedNotificationAttribute") __attribute__((weak_import));
extern const CFStringRef rasm_raw_ns_accessibility_supports_main_thread_idle_notification_attribute __asm__("_NSAccessibilitySupportsMainThreadIdleNotificationAttribute") __attribute__((weak_import));
extern const CFStringRef rasm_raw_ns_accessibility_user_input_labels_attribute __asm__("_NSAccessibilityUserInputLabelsAttribute") __attribute__((weak_import));
extern const CFStringRef rasm_raw_ns_accessibility_scroll_to_show_descendant_parameterized_attribute_action __asm__("_NSAccessibilityScrollToShowDescendantParameterizedAttributeAction")
    __attribute__((weak_import));
extern const CFStringRef rasm_raw_ns_accessibility_segment_subrole __asm__("_NSAccessibilitySegmentSubrole") __attribute__((weak_import));
extern const CFStringRef rasm_raw_ns_accessibility_event_processed_notification __asm__("_NSAccessibilityEventProcessedNotification") __attribute__((weak_import));
extern const CFStringRef rasm_raw_ns_accessibility_focused_tab_changed_notification __asm__("_NSAccessibilityFocusedTabChangedNotification") __attribute__((weak_import));
extern const CFStringRef rasm_raw_ns_accessibility_main_thread_idle_notification __asm__("_NSAccessibilityMainThreadIdleNotification") __attribute__((weak_import));
extern const CFStringRef rasm_raw_ns_accessibility_remote_application_elements_added_notification __asm__("_NSAccessibilityRemoteApplicationElementsAddedNotification") __attribute__((weak_import));
extern const CFStringRef rasm_raw_ns_accessibility_remote_application_elements_removed_notification __asm__("_NSAccessibilityRemoteApplicationElementsRemovedNotification")
    __attribute__((weak_import));
extern const CFStringRef rasm_raw_ns_accessibility_event_source_process_id_key __asm__("_NSAccessibilityEventSourceProcessIDKey") __attribute__((weak_import));
extern const CFStringRef rasm_raw_ns_accessibility_event_source_state_id_key __asm__("_NSAccessibilityEventSourceStateIDKey") __attribute__((weak_import));
extern const CFStringRef rasm_raw_ns_accessibility_event_source_user_data_key __asm__("_NSAccessibilityEventSourceUserDataKey") __attribute__((weak_import));
extern const CFStringRef rasm_raw_ns_accessibility_remote_application_elements_key __asm__("_NSAccessibilityRemoteApplicationElementsKey") __attribute__((weak_import));
extern const CFStringRef rasm_raw_ns_accessibility_section_description_key __asm__("_NSAccessibilitySectionDescriptionKey") __attribute__((weak_import));
extern const CFStringRef rasm_raw_ns_accessibility_section_object_key __asm__("_NSAccessibilitySectionObjectKey") __attribute__((weak_import));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

constexpr std::array<const CFStringRef*, 21U> k_ax_symbols{
    &rasm_raw_ns_accessibility_content_size_attribute,
    &rasm_raw_ns_accessibility_enhanced_user_interface_attribute,
    &rasm_raw_ns_accessibility_full_screen_attribute,
    &rasm_raw_ns_accessibility_preferred_language_attribute,
    &rasm_raw_ns_accessibility_sections_attribute,
    &rasm_raw_ns_accessibility_supports_event_processed_notification_attribute,
    &rasm_raw_ns_accessibility_supports_main_thread_idle_notification_attribute,
    &rasm_raw_ns_accessibility_user_input_labels_attribute,
    &rasm_raw_ns_accessibility_scroll_to_show_descendant_parameterized_attribute_action,
    &rasm_raw_ns_accessibility_segment_subrole,
    &rasm_raw_ns_accessibility_event_processed_notification,
    &rasm_raw_ns_accessibility_focused_tab_changed_notification,
    &rasm_raw_ns_accessibility_main_thread_idle_notification,
    &rasm_raw_ns_accessibility_remote_application_elements_added_notification,
    &rasm_raw_ns_accessibility_remote_application_elements_removed_notification,
    &rasm_raw_ns_accessibility_event_source_process_id_key,
    &rasm_raw_ns_accessibility_event_source_state_id_key,
    &rasm_raw_ns_accessibility_event_source_user_data_key,
    &rasm_raw_ns_accessibility_remote_application_elements_key,
    &rasm_raw_ns_accessibility_section_description_key,
    &rasm_raw_ns_accessibility_section_object_key,
};

}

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

extern "C" CFStringRef _Nullable rasm_ax_symbol_get(const rasm_ax_symbol symbol) noexcept {
    const auto index = static_cast<std::size_t>(symbol);
    const CFStringRef* const slot = index < k_ax_symbols.size() ? k_ax_symbols[index] : nullptr;
    return slot != nullptr ? *slot : nullptr;
}
