#pragma once

#include <stdbool.h>

#include <ApplicationServices/ApplicationServices.h> // IWYU pragma: export
#include <CoreFoundation/CFArray.h>
#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFData.h>
#include <CoreFoundation/CFDictionary.h>
#include <CoreGraphics/CGWindow.h>

#ifdef __OBJC__
#import <AppKit/NSAccessibilityConstants.h>
#import <AppKit/NSWindow.h>
#import <Foundation/NSString.h>
#endif

#include "weak_symbol.h"

CF_EXTERN_C_BEGIN
CF_ASSUME_NONNULL_BEGIN

// --- [VALUES] --------------------------------------------------------------------------

// --- [KEYS]

#define AX_HIERARCHY_KEYS(X) \
    X(ArrayAttributes) X(SkipInspectionForAttributes) X(MaxArrayCount) X(MaxDepth) X(ReturnAttributeErrors) X(TruncateStrings) X(IncompleteResult) X(ResultCount) X(ResultError) X(ResultValue)

CF_IMPLICIT_BRIDGING_ENABLED
#define AX_HIERARCHY_DECLARE(name) [[clang::weak_import]] extern const CFStringRef kAXUIElementCopyHierarchy##name##Key;
AX_HIERARCHY_KEYS(AX_HIERARCHY_DECLARE)
#undef AX_HIERARCHY_DECLARE
CF_IMPLICIT_BRIDGING_DISABLED

#ifdef __OBJC__

// --- [NAMES]

#define AX_NAME(type, name, stem, kind) SPI_WEAK_OBJECT(NSAccessibility##type, ax_##name, NSAccessibility##stem##kind, @"AX" #stem)
AX_NAME(AttributeName, content_size_attribute, ContentSize, Attribute)
AX_NAME(AttributeName, enhanced_user_interface_attribute, EnhancedUserInterface, Attribute)
AX_NAME(AttributeName, full_screen_attribute, FullScreen, Attribute)
AX_NAME(AttributeName, preferred_language_attribute, PreferredLanguage, Attribute)
AX_NAME(AttributeName, sections_attribute, Sections, Attribute)
AX_NAME(AttributeName, supports_main_thread_idle_attribute, SupportsMainThreadIdleNotification, Attribute)
AX_NAME(AttributeName, user_input_labels_attribute, UserInputLabels, Attribute)
AX_NAME(NotificationName, event_processed_notification, EventProcessed, Notification)
AX_NAME(NotificationName, focused_tab_changed_notification, FocusedTabChanged, Notification)
AX_NAME(NotificationName, main_thread_idle_notification, MainThreadIdle, Notification)
AX_NAME(NotificationName, remote_elements_added_notification, RemoteApplicationElementsAdded, Notification)
AX_NAME(NotificationName, remote_elements_removed_notification, RemoteApplicationElementsRemoved, Notification)
AX_NAME(NotificationUserInfoKey, event_source_process_id_key, EventSourceProcessIDKey, )
AX_NAME(NotificationUserInfoKey, event_source_user_data_key, EventSourceUserDataKey, )
AX_NAME(NotificationUserInfoKey, remote_application_elements_key, RemoteApplicationElementsKey, )
AX_NAME(Subrole, segment_subrole, Segment, Subrole)
#undef AX_NAME

SPI_WEAK_OBJECT(NSAccessibilityAttributeName, ax_frame_attribute, _NSAccessibilityFrameAttribute, @"AXFrame")
SPI_WEAK_OBJECT(NSAccessibilityAttributeName, ax_supports_event_processed_attribute, NSAccessibilitySupportsEventProcessedNotificationAttribute, @"AXSupportsEventProcessedAttribute")
SPI_WEAK_OBJECT(NSAccessibilityNotificationUserInfoKey, ax_event_source_state_id_key, NSAccessibilityEventSourceStateIDKey, @"AXEventSourceStateID")
SPI_WEAK_OBJECT(NSAccessibilityParameterizedAttributeName, ax_scroll_to_show_descendant_attribute, NSAccessibilityScrollToShowDescendantParameterizedAttributeAction, @"AXScrollToShowDescendant")

#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __OBJC__

// --- [WINDOW_ZOOM]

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

// --- [ELEMENTS]

SPI_WEAK_SYMBOL(CF_RETURNS_RETAINED AXUIElementRef _Nullable, ax_ui_element_create_with_remote_token, _AXUIElementCreateWithRemoteToken, CFDataRef token);
SPI_WEAK_SYMBOL(AXError, ax_ui_element_get_actual_pid, _AXUIElementGetActualPid, AXUIElementRef element, pid_t* pid);
SPI_WEAK_SYMBOL(AXError, ax_ui_element_get_window, _AXUIElementGetWindow, AXUIElementRef element, CGWindowID* window);

// --- [HIERARCHY]

SPI_WEAK_IMPORT(AXError,
    ax_ui_element_copy_hierarchy,
    AXUIElementCopyHierarchy,
    AXUIElementRef element,
    CFArrayRef attributes,
    CFDictionaryRef _Nullable options,
    CFTypeRef _Nullable* _Nonnull CF_RETURNS_RETAINED result)
CF_SWIFT_NAME(_AXUIElementCopyHierarchy(_:_:_:_:));

[[gnu::nothrow]] static inline bool ax_ui_element_hierarchy_is_available(void) {
#define AX_HIERARCHY_PRESENT(name) &&(&kAXUIElementCopyHierarchy##name##Key != nullptr && kAXUIElementCopyHierarchy##name##Key != nullptr)
    return &ax_ui_element_copy_hierarchy != nullptr AX_HIERARCHY_KEYS(AX_HIERARCHY_PRESENT);
#undef AX_HIERARCHY_PRESENT
}

#undef AX_HIERARCHY_KEYS

CF_ASSUME_NONNULL_END
CF_EXTERN_C_END
