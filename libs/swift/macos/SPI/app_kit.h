#pragma once

#import <AppKit/AppKit.h>

NS_ASSUME_NONNULL_BEGIN

// --- [CONSTANTS] -----------------------------------------------------------------------

// --- [WORKSPACE]

#define kNSApplicationProcessSerialNumberHighKey CFSTR("NSApplicationProcessSerialNumberHigh")
#define kNSApplicationProcessSerialNumberLowKey CFSTR("NSApplicationProcessSerialNumberLow")

// --- [PASTEBOARD]

#define kNSPasteboardServerPath "/usr/libexec/pboard"

// --- [ACCESSIBILITY]

APPKIT_EXTERN const NSAccessibilityAttributeName NSAccessibilityContentSizeAttribute NS_SWIFT_NAME(contentSize);
APPKIT_EXTERN const NSAccessibilityAttributeName NSAccessibilityEnhancedUserInterfaceAttribute NS_SWIFT_NAME(enhancedUserInterface);
APPKIT_EXTERN const NSAccessibilityAttributeName NSAccessibilityFullScreenAttribute NS_SWIFT_NAME(fullScreen);
APPKIT_EXTERN const NSAccessibilityAttributeName NSAccessibilityPreferredLanguageAttribute NS_SWIFT_NAME(preferredLanguage);
APPKIT_EXTERN const NSAccessibilityAttributeName NSAccessibilitySectionsAttribute NS_SWIFT_NAME(sections);
APPKIT_EXTERN const NSAccessibilityAttributeName NSAccessibilitySupportsEventProcessedNotificationAttribute NS_SWIFT_NAME(supportsEventProcessedNotification);
APPKIT_EXTERN const NSAccessibilityAttributeName NSAccessibilitySupportsMainThreadIdleNotificationAttribute NS_SWIFT_NAME(supportsMainThreadIdleNotification);
APPKIT_EXTERN const NSAccessibilityAttributeName NSAccessibilityUserInputLabelsAttribute NS_SWIFT_NAME(userInputLabels);
APPKIT_EXTERN const NSAccessibilityParameterizedAttributeName NSAccessibilityScrollToShowDescendantParameterizedAttributeAction NS_SWIFT_NAME(scrollToShowDescendant);
APPKIT_EXTERN const NSAccessibilitySubrole NSAccessibilitySegmentSubrole NS_SWIFT_NAME(segment);
APPKIT_EXTERN const NSAccessibilityNotificationName NSAccessibilityEventProcessedNotification NS_SWIFT_NAME(eventProcessed);
APPKIT_EXTERN const NSAccessibilityNotificationName NSAccessibilityFocusedTabChangedNotification NS_SWIFT_NAME(focusedTabChanged);
APPKIT_EXTERN const NSAccessibilityNotificationName NSAccessibilityMainThreadIdleNotification NS_SWIFT_NAME(mainThreadIdle);
APPKIT_EXTERN const NSAccessibilityNotificationName NSAccessibilityRemoteApplicationElementsAddedNotification NS_SWIFT_NAME(remoteApplicationElementsAdded);
APPKIT_EXTERN const NSAccessibilityNotificationName NSAccessibilityRemoteApplicationElementsRemovedNotification NS_SWIFT_NAME(remoteApplicationElementsRemoved);
APPKIT_EXTERN const NSAccessibilityNotificationUserInfoKey NSAccessibilityEventSourceProcessIDKey NS_SWIFT_NAME(eventSourceProcessID);
APPKIT_EXTERN const NSAccessibilityNotificationUserInfoKey NSAccessibilityEventSourceStateIDKey NS_SWIFT_NAME(eventSourceStateID);
APPKIT_EXTERN const NSAccessibilityNotificationUserInfoKey NSAccessibilityEventSourceUserDataKey NS_SWIFT_NAME(eventSourceUserData);
APPKIT_EXTERN const NSAccessibilityNotificationUserInfoKey NSAccessibilityRemoteApplicationElementsKey NS_SWIFT_NAME(remoteApplicationElements);
APPKIT_EXTERN NSString* const NSAccessibilitySectionDescriptionKey NS_SWIFT_NAME(sectionDescriptionKey);
APPKIT_EXTERN NSString* const NSAccessibilitySectionObjectKey NS_SWIFT_NAME(sectionObjectKey);

// --- [MODELS] --------------------------------------------------------------------------

@interface NSApplication (SPI)
- (void)_orderFrontModalWindow:(NSWindow*)window relativeToWindow:(nullable NSWindow*)relative;
@end

@interface NSCursor (SPI)
- (NSInteger)_coreCursorType;
@end

@interface NSWindow (SPI)
- (void)setIsVisible:(BOOL)visible;
@end

NS_ASSUME_NONNULL_END
