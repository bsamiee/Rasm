#pragma once

#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <Carbon/Carbon.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#if defined(__has_feature) && __has_feature(modules)
@import SPI.SkyLight;
#else
#import <SkyLight.h>
#endif

#include <ptrcheck.h>
#include <stdbool.h>

#ifdef __cplusplus
#include <cstddef>
#include <cstdint>
#else
#include <stddef.h>
#include <stdint.h>
#endif

#ifdef __cplusplus
#define CAUTOMATION_EXTERN_C_BEGIN \
    extern "C" { \
    _Pragma("clang assume_nonnull begin")
#define CAUTOMATION_EXTERN_C_END \
    _Pragma("clang assume_nonnull end") \
    }
#else
#define CAUTOMATION_EXTERN_C_BEGIN _Pragma("clang assume_nonnull begin")
#define CAUTOMATION_EXTERN_C_END _Pragma("clang assume_nonnull end")
#endif

CAUTOMATION_EXTERN_C_BEGIN

// --- [TYPES] ---------------------------------------------------------------------------

typedef CF_OPTIONS(uint32_t, CAAXElementMetaFlags) {
    CAAXElementMetaFlagsHasWindow CF_SWIFT_NAME(hasWindow) = 1U << 0U,
    CAAXElementMetaFlagsHasRowCount CF_SWIFT_NAME(hasRowCount) = 1U << 1U,
    CAAXElementMetaFlagsHasSettable CF_SWIFT_NAME(hasSettable) = 1U << 2U,
} CF_SWIFT_NAME(AXElementMetaFlags);

typedef struct CAAXElementMeta {
    int64_t row_count CF_SWIFT_NAME(rowCount);
    CGWindowID window;
    AXError error;
    CAAXElementMetaFlags flags;
    bool settable;
} CAAXElementMeta CF_SWIFT_NAME(AXElementMeta);

typedef CF_OPTIONS(uint32_t, CAWindowEventFields) {
    CAWindowEventFieldsHasWindow CF_SWIFT_NAME(hasWindow) = 1U << 0U,
    CAWindowEventFieldsHasOwner CF_SWIFT_NAME(hasOwner) = 1U << 1U,
    CAWindowEventFieldsHasSpace CF_SWIFT_NAME(hasSpace) = 1U << 2U,
} CF_SWIFT_NAME(WindowEventFields);

typedef struct CAWindowEvent {
    uint64_t space;
    SLSWindowNotification type;
    CGWindowID window;
    pid_t owner;
    CAWindowEventFields fields;
} CAWindowEvent CF_SWIFT_NAME(WindowEvent);

CAUTOMATION_EXTERN_C_END

// --- [SERVICES] ------------------------------------------------------------------------

NS_ASSUME_NONNULL_BEGIN

NS_SWIFT_SENDABLE
NS_SWIFT_NAME(AXNotificationObserver)
@interface CAAXObserver : NSObject
@property (nonatomic, readonly) AXError status;
- (instancetype)initWithPID:(pid_t)pid
                    handler:(void (^NS_SWIFT_SENDABLE)(AXUIElementRef element, NSAccessibilityNotificationName notification, NSDictionary<NSString*, id>* user_info))handler NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
- (AXError)addNotification:(NSAccessibilityNotificationName)notification forElement:(AXUIElementRef)element;
- (AXError)removeNotification:(NSAccessibilityNotificationName)notification forElement:(AXUIElementRef)element;
- (void)startOnMainRunLoop;
- (void)invalidate;
@end

NS_SWIFT_SENDABLE
NS_SWIFT_NAME(WindowObserver)
@interface CAWindowObserver : NSObject
@property (nonatomic, readonly) CGError status;
- (instancetype)initWithNotifications:(NSArray<NSNumber*>*)notifications handler:(void (^NS_SWIFT_SENDABLE)(CAWindowEvent event))handler NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
- (CGError)requestWindows:(NSArray<NSNumber*>*)windows;
- (void)invalidate;
@end

NS_SWIFT_SENDABLE
NS_SWIFT_NAME(UnicodeKeyLayout)
@interface CAUnicodeKeyLayout : NSObject
- (nullable instancetype)initWithData:(NSData*)data keyboardType:(CGEventSourceKeyboardType)keyboard_type NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
- (void)enumerateKeystrokesTypingText:(NSString*)text
                              command:(BOOL)command
                              visitor:(void(CF_NOESCAPE ^)(CGKeyCode key_code, CGEventFlags flags))visitor NS_SWIFT_NAME(enumerateKeystrokes(typing:command:visitor:));
@end

NS_SWIFT_NAME(CursorCatalog)
@interface CACursorCatalog : NSObject
- (void)identifySystem:(void(CF_NOESCAPE ^)(NSString* name))on_system custom:(void(CF_NOESCAPE ^)(NSData* digest, CGPoint hot_spot, CGSize size))on_custom NS_SWIFT_NAME(identify(system:custom:));
@end

NS_ASSUME_NONNULL_END

CAUTOMATION_EXTERN_C_BEGIN

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ACCESSIBILITY]

__attribute__((nothrow)) CAAXElementMeta ca_ax_read_element(AXUIElementRef element,
                                                            void(CF_NOESCAPE ^ on_attribute)(NSAccessibilityAttributeName name, id value),
                                                            void(CF_NOESCAPE ^ on_action)(NSAccessibilityActionName action, NSString* _Nullable description),
                                                            bool(CF_NOESCAPE ^ needs_description)(NSAccessibilityActionName action))
    NS_SWIFT_NAME(axReadElement(_:onAttribute:onAction:needsDescription:));

// --- [DISPLAY]

__attribute__((nothrow)) bool ca_images_changed(CGImageRef first, CGImageRef second, CGImageRef after) CF_SWIFT_NAME(imagesChanged(first:second:after:));
__attribute__((nothrow)) void
ca_image_region_contrasts(CGImageRef image, size_t count, const CGRect* __counted_by(count) __attribute__((noescape)) regions, float* __counted_by(count) __attribute__((noescape)) contrasts)
    CF_SWIFT_NAME(imageRegionContrasts(_:count:regions:contrasts:));

CAUTOMATION_EXTERN_C_END
