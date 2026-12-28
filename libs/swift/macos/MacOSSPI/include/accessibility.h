#pragma once

#include <ApplicationServices/ApplicationServices.h> // IWYU pragma: export
#include <CoreFoundation/CFArray.h>
#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFData.h>
#include <CoreFoundation/CFDictionary.h>
#include <CoreFoundation/CFString.h>
#include <CoreGraphics/CGWindow.h>
#include <stdbool.h>
#include <sys/types.h>

#include "weak_symbol.h"

#ifdef __OBJC__
#import <AppKit/NSAccessibilityConstants.h>
#import <AppKit/NSWindow.h>
#import <Foundation/NSString.h>

// --- [OPERATIONS] ----------------------------------------------------------------------

@interface NSWindow (MacOSSPI)
- (void)_zoomFill:(nullable id)sender;
- (void)_zoomCenter:(nullable id)sender;
- (void)_zoomLeft:(nullable id)sender;
- (void)_zoomRight:(nullable id)sender;
- (void)_zoomTop:(nullable id)sender;
- (void)_zoomBottom:(nullable id)sender;
- (void)_zoomTopLeft:(nullable id)sender;
- (void)_zoomTopRight:(nullable id)sender;
- (void)_zoomBottomLeft:(nullable id)sender;
- (void)_zoomBottomRight:(nullable id)sender;
- (void)_zoomUndo:(nullable id)sender;
@end
#endif

CF_EXTERN_C_BEGIN
CF_ASSUME_NONNULL_BEGIN

#ifdef __OBJC__
#define AX_ATTRIBUTE(name, stem) SPI_WEAK_OBJECT(NSAccessibilityAttributeName, ax_##name##_attribute, NSAccessibility##stem##Attribute, @"AX" #stem)
AX_ATTRIBUTE(content_size, ContentSize)
AX_ATTRIBUTE(enhanced_user_interface, EnhancedUserInterface)
SPI_WEAK_OBJECT(NSAccessibilityAttributeName, ax_frame_attribute, _NSAccessibilityFrameAttribute, @"AXFrame")
AX_ATTRIBUTE(full_screen, FullScreen)
AX_ATTRIBUTE(preferred_language, PreferredLanguage)
AX_ATTRIBUTE(sections, Sections)
SPI_WEAK_OBJECT(NSAccessibilityAttributeName, ax_supports_event_processed_attribute, NSAccessibilitySupportsEventProcessedNotificationAttribute, @"AXSupportsEventProcessedAttribute")
AX_ATTRIBUTE(supports_main_thread_idle, SupportsMainThreadIdleNotification)
AX_ATTRIBUTE(user_input_labels, UserInputLabels)
#undef AX_ATTRIBUTE

SPI_WEAK_OBJECT(NSAccessibilityParameterizedAttributeName, ax_scroll_to_show_descendant_attribute, NSAccessibilityScrollToShowDescendantParameterizedAttributeAction, @"AXScrollToShowDescendant")
SPI_WEAK_OBJECT(NSAccessibilitySubrole, ax_segment_subrole, NSAccessibilitySegmentSubrole, @"AXSegment")

#define AX_NOTIFICATION(name, stem) SPI_WEAK_OBJECT(NSAccessibilityNotificationName, ax_##name##_notification, NSAccessibility##stem##Notification, @"AX" #stem)
AX_NOTIFICATION(event_processed, EventProcessed)
AX_NOTIFICATION(focused_tab_changed, FocusedTabChanged)
AX_NOTIFICATION(main_thread_idle, MainThreadIdle)
AX_NOTIFICATION(remote_elements_added, RemoteApplicationElementsAdded)
AX_NOTIFICATION(remote_elements_removed, RemoteApplicationElementsRemoved)
#undef AX_NOTIFICATION

#define AX_INFO_KEY(name, key) SPI_WEAK_OBJECT(NSAccessibilityNotificationUserInfoKey, ax_##name##_key, NSAccessibility##key, @"AX" #key)
AX_INFO_KEY(event_source_process_id, EventSourceProcessIDKey)
SPI_WEAK_OBJECT(NSAccessibilityNotificationUserInfoKey, ax_event_source_state_id_key, NSAccessibilityEventSourceStateIDKey, @"AXEventSourceStateID")
AX_INFO_KEY(event_source_user_data, EventSourceUserDataKey)
AX_INFO_KEY(remote_application_elements, RemoteApplicationElementsKey)
#undef AX_INFO_KEY
#endif

SPI_WEAK_SYMBOL(AXError, ax_ui_element_get_window, _AXUIElementGetWindow, AXUIElementRef element, CGWindowID* window);
SPI_WEAK_SYMBOL(AXError, ax_ui_element_get_actual_pid, _AXUIElementGetActualPid, AXUIElementRef element, pid_t* pid);
SPI_WEAK_SYMBOL(CF_RETURNS_RETAINED AXUIElementRef _Nullable, ax_ui_element_create_with_remote_token, _AXUIElementCreateWithRemoteToken, CFDataRef token);
SPI_WEAK_IMPORT(AXError,
    ax_ui_element_copy_hierarchy,
    AXUIElementCopyHierarchy,
    AXUIElementRef element,
    CFArrayRef attributes,
    CFDictionaryRef _Nullable options,
    CFTypeRef _Nullable* _Nonnull CF_RETURNS_RETAINED result);

#define AX_HIERARCHY_KEYS(X) \
    X(ArrayAttributes) X(SkipInspectionForAttributes) X(MaxArrayCount) X(MaxDepth) X(ReturnAttributeErrors) X(TruncateStrings) X(IncompleteResult) X(ResultCount) X(ResultError) X(ResultValue)

CF_IMPLICIT_BRIDGING_ENABLED
#define AX_HIERARCHY_DECLARE(name) [[clang::weak_import]] extern const CFStringRef kAXUIElementCopyHierarchy##name##Key;
AX_HIERARCHY_KEYS(AX_HIERARCHY_DECLARE)
#undef AX_HIERARCHY_DECLARE
CF_IMPLICIT_BRIDGING_DISABLED

[[gnu::nothrow]] static inline bool ax_ui_element_hierarchy_is_available(void) {
#define AX_HIERARCHY_PRESENT(name) && (&kAXUIElementCopyHierarchy##name##Key != nullptr && kAXUIElementCopyHierarchy##name##Key != nullptr)
    return &ax_ui_element_copy_hierarchy != nullptr AX_HIERARCHY_KEYS(AX_HIERARCHY_PRESENT);
#undef AX_HIERARCHY_PRESENT
}

#undef AX_HIERARCHY_KEYS

CF_ASSUME_NONNULL_END
CF_EXTERN_C_END
