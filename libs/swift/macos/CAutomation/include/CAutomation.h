#pragma once

#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <Carbon/Carbon.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreText/CoreText.h>
#import <Foundation/Foundation.h>
#if defined(__has_feature) && __has_feature(modules)
@import SPI;
#else
#import <SPI.h>
#endif

#ifdef __cplusplus
#include <stdbool.h>
#include <cstdint>
#else
#include <stdbool.h>
#include <stdint.h>
#endif

#include "AccessibilityConstants.h"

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

typedef struct CAAXPIDResult {
    AXError error;
    pid_t pid;
} CAAXPIDResult CF_SWIFT_NAME(AXPIDResult);

typedef struct CAAXWindowResult {
    AXError error;
    CGWindowID window;
} CAAXWindowResult CF_SWIFT_NAME(AXWindowResult);

typedef struct CAAXBoolResult {
    AXError error;
    uint8_t value;
} CAAXBoolResult CF_SWIFT_NAME(AXBoolResult);

typedef struct CAAXCountResult {
    int64_t count;
    AXError error;
} CAAXCountResult CF_SWIFT_NAME(AXCountResult);

typedef struct CAAXDecodedValue {
    CGRect rect;
    CGPoint point;
    CGSize size;
    CFRange range;
    AXValueType type;
    AXError error;
} CAAXDecodedValue CF_SWIFT_NAME(AXDecodedValue);

typedef struct CAAXElementMeta {
    int64_t rowCount;
    CGWindowID window;
    AXError error;
    AXError actionError;
    AXError metaError;
    int8_t settable;
    uint8_t hasWindow;
    uint8_t hasRowCount;
} CAAXElementMeta CF_SWIFT_NAME(AXElementMeta);

typedef struct CAKeystroke {
    uint64_t eventFlags;
    uint64_t leadEventFlags;
    uint16_t keyCode;
    uint16_t leadKeyCode;
    uint8_t hasLead;
    uint8_t found;
} CAKeystroke CF_SWIFT_NAME(Keystroke);

typedef struct CATypographicBounds {
    double advance;
    CGFloat ascent;
    CGFloat descent;
    CGFloat leading;
} CATypographicBounds CF_SWIFT_NAME(TypographicBounds);

typedef struct CAWSPSNResult {
    CGError error;
    ProcessSerialNumber serial;
    uint8_t found;
} CAWSPSNResult CF_SWIFT_NAME(WSPSNResult);

typedef struct CAWSPIDResult {
    CGError error;
    pid_t pid;
} CAWSPIDResult CF_SWIFT_NAME(WSPIDResult);

typedef struct CAWSPIDVersion {
    CGError error;
    pid_t pid;
    uint32_t version;
} CAWSPIDVersion CF_SWIFT_NAME(WSPIDVersion);

typedef struct CAWSWindowHit {
    CGError error;
    CGPoint local;
    CGWindowID window;
    pid_t ownerPID;
} CAWSWindowHit CF_SWIFT_NAME(WSWindowHit);

typedef struct CAWSUnresponsive {
    CGError error;
    double seconds;
    uint32_t flags;
} CAWSUnresponsive CF_SWIFT_NAME(WSUnresponsive);

// --- [CONSTANTS] -----------------------------------------------------------------------

#define CA_AX_DECLARE(Type, Name, SwiftName, Sym) extern const Type ca_ax_##Name NS_SWIFT_NAME(SwiftName);
CA_AX_CONSTANTS(CA_AX_DECLARE)
#undef CA_AX_DECLARE

extern const CGEventType ca_appkit_defined_event_type CF_SWIFT_NAME(appKitDefinedEventType);
extern const AXMenuItemModifiers ca_function_modifier CF_SWIFT_NAME(functionModifier);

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
- (instancetype)initWithNotifications:(NSArray<NSNumber*>*)notifications
                              handler:(void (^NS_SWIFT_SENDABLE)(SLSWindowNotification type, CGWindowID window, pid_t owner, uint64_t space, uint8_t hasWindow, uint8_t hasOwner, uint8_t hasSpace))handler
    NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
- (CGError)requestWindows:(NSArray<NSNumber*>*)windows;
- (void)invalidate;
@end

NS_ASSUME_NONNULL_END

CAUTOMATION_EXTERN_C_BEGIN

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ACCESSIBILITY]

__attribute__((nothrow)) CAAXPIDResult ca_ax_pid(AXUIElementRef element) CF_SWIFT_NAME(axPID(of:));
__attribute__((nothrow)) CAAXPIDResult ca_ax_actual_pid(AXUIElementRef element) CF_SWIFT_NAME(axActualPID(of:));
__attribute__((nothrow)) CAAXWindowResult ca_ax_window_number(AXUIElementRef element) CF_SWIFT_NAME(axWindowNumber(of:));
__attribute__((nothrow)) CAAXBoolResult ca_ax_is_attribute_settable(AXUIElementRef element, NSAccessibilityAttributeName attribute) NS_SWIFT_NAME(axIsAttributeSettable(_:attribute:));
__attribute__((nothrow)) CAAXCountResult ca_ax_attribute_value_count(AXUIElementRef element, NSAccessibilityAttributeName attribute) NS_SWIFT_NAME(axAttributeValueCount(_:attribute:));
__attribute__((nothrow)) CAAXElementMeta ca_ax_read_element(AXUIElementRef element,
                                                            void (CF_NOESCAPE ^on_attribute)(NSAccessibilityAttributeName name, id value),
                                                            void (CF_NOESCAPE ^on_action)(NSAccessibilityActionName action, NSString* _Nullable description),
                                                            bool (CF_NOESCAPE ^needs_description)(NSAccessibilityActionName action))
    NS_SWIFT_NAME(axReadElement(_:onAttribute:onAction:needsDescription:));
__attribute__((nothrow)) AXError ca_ax_copy_attribute_value(AXUIElementRef element, NSAccessibilityAttributeName attribute, void (CF_NOESCAPE ^handler)(id _Nullable value))
    NS_SWIFT_NAME(axCopyAttribute(_:attribute:handler:));
__attribute__((nothrow)) AXError ca_ax_copy_multiple_attribute_values(AXUIElementRef element,
                                                                      NSArray<NSAccessibilityAttributeName>* attributes,
                                                                      AXCopyMultipleAttributeOptions options,
                                                                      void (CF_NOESCAPE ^handler)(NSArray<id>* values)) NS_SWIFT_NAME(axCopyAttributes(_:attributes:options:handler:));
__attribute__((nothrow)) AXError ca_ax_copy_attribute_values(AXUIElementRef element,
                                                             NSAccessibilityAttributeName attribute,
                                                             int64_t index,
                                                             int64_t max_values,
                                                             void (CF_NOESCAPE ^handler)(NSArray<id>* values)) NS_SWIFT_NAME(axCopyAttributeValues(_:attribute:index:maxValues:handler:));
__attribute__((nothrow)) AXError ca_ax_copy_action_names(AXUIElementRef element, void (CF_NOESCAPE ^handler)(NSArray<NSString*>* names)) NS_SWIFT_NAME(axCopyActionNames(_:handler:));
__attribute__((nothrow)) AXError ca_ax_copy_parameterized_attribute_names(AXUIElementRef element, void (CF_NOESCAPE ^handler)(NSArray<NSString*>* names))
    NS_SWIFT_NAME(axCopyParameterizedAttributeNames(_:handler:));
__attribute__((nothrow)) AXError ca_ax_copy_parameterized_attribute_value(AXUIElementRef element,
                                                                          NSAccessibilityParameterizedAttributeName attribute,
                                                                          id parameter,
                                                                          void (CF_NOESCAPE ^handler)(id _Nullable value)) NS_SWIFT_NAME(axCopyParameterizedAttribute(_:attribute:parameter:handler:));
__attribute__((nothrow)) AXError ca_ax_copy_element_at_position(AXUIElementRef element, float pos_x, float pos_y, void (CF_NOESCAPE ^handler)(AXUIElementRef _Nullable found))
    NS_SWIFT_NAME(axElementAtPosition(_:x:y:handler:));

// --- [VALUES]

__attribute__((nothrow)) AXValueRef _Nullable ca_ax_value_from_point(CGPoint value) CF_RETURNS_RETAINED CF_SWIFT_NAME(axValue(point:));
__attribute__((nothrow)) AXValueRef _Nullable ca_ax_value_from_size(CGSize value) CF_RETURNS_RETAINED CF_SWIFT_NAME(axValue(size:));
__attribute__((nothrow)) AXValueRef _Nullable ca_ax_value_from_rect(CGRect value) CF_RETURNS_RETAINED CF_SWIFT_NAME(axValue(rect:));
__attribute__((nothrow)) AXValueRef _Nullable ca_ax_value_from_range(CFRange value) CF_RETURNS_RETAINED CF_SWIFT_NAME(axValue(range:));
__attribute__((nothrow)) CAAXDecodedValue ca_ax_decode_value(AXValueRef value) CF_SWIFT_NAME(axDecodeValue(_:));
__attribute__((nothrow)) AXUIElementRef _Nullable ca_cast_ax_ui_element(id value) CF_RETURNS_RETAINED CF_SWIFT_NAME(castAXUIElement(_:));
__attribute__((nothrow)) AXValueRef _Nullable ca_cast_ax_value(id value) CF_RETURNS_RETAINED CF_SWIFT_NAME(castAXValue(_:));
__attribute__((nothrow)) CGColorRef _Nullable ca_cast_cg_color(id value) CF_RETURNS_RETAINED CF_SWIFT_NAME(castCGColor(_:));
__attribute__((nothrow)) AXTextMarkerRangeRef _Nullable ca_cast_ax_text_marker_range(id value) CF_RETURNS_RETAINED CF_SWIFT_NAME(castAXTextMarkerRange(_:));
__attribute__((nothrow)) AXTextMarkerRef _Nullable ca_cast_ax_text_marker(id value) CF_RETURNS_RETAINED CF_SWIFT_NAME(castAXTextMarker(_:));

// --- [KEYBOARD]

__attribute__((nothrow)) void ca_keyboard_refresh(uint32_t keyboard_type) CF_SWIFT_NAME(keyboardRefresh(type:));
__attribute__((nothrow)) CAKeystroke ca_keyboard_lookup(uint32_t keyboard_type, NSString* text, bool command_held) NS_SWIFT_NAME(keyboardLookup(type:text:command:));
__attribute__((nothrow)) void ca_keyboard_set_unicode(CGEventRef event, NSString* text) NS_SWIFT_NAME(keyboardSetUnicode(_:text:));
__attribute__((nothrow)) OSStatus ca_enumerate_symbolic_hot_keys(void (CF_NOESCAPE ^visitor)(int32_t key_code, uint32_t modifiers)) NS_SWIFT_NAME(enumerateSymbolicHotKeys(_:));

// --- [WINDOW_SERVER]

__attribute__((nothrow)) CAWSPSNResult ca_ws_find_psn(pid_t pid) CF_SWIFT_NAME(wsFindPSN(pid:));
__attribute__((nothrow)) CAWSPSNResult ca_ws_front_psn(void) CF_SWIFT_NAME(wsFrontPSN());
__attribute__((nothrow)) CAWSPSNResult ca_ws_key_focus_psn(void) CF_SWIFT_NAME(wsKeyFocusPSN());
__attribute__((nothrow)) CAWSPIDResult ca_ws_psn_pid(ProcessSerialNumber serial) CF_SWIFT_NAME(wsPID(of:));
__attribute__((nothrow)) CAWSPIDVersion ca_ws_psn_pid_version(ProcessSerialNumber serial) CF_SWIFT_NAME(wsPIDAndVersion(of:));
__attribute__((nothrow)) CAWSWindowHit ca_ws_find_window(CGPoint screen) CF_SWIFT_NAME(wsFindWindow(at:));
__attribute__((nothrow)) CGError ca_ws_post_event_to_psn(CGEventRef event, ProcessSerialNumber serial) CF_SWIFT_NAME(wsPostEvent(_:to:));
__attribute__((nothrow)) bool ca_ws_authenticate_event(CGEventRef event, pid_t pid, uint32_t version) CF_SWIFT_NAME(wsAuthenticateEvent(_:pid:version:));
__attribute__((nothrow)) CAWSUnresponsive ca_ws_unresponsive_status(ProcessSerialNumber serial) CF_SWIFT_NAME(wsUnresponsiveStatus(of:));
__attribute__((nothrow)) void ca_ws_set_window_location(CGEventRef event, CGPoint location) CF_SWIFT_NAME(wsSetWindowLocation(_:_:));
__attribute__((nothrow)) CGImageRef _Nullable ca_ws_capture_window(CGWindowID window) CF_RETURNS_RETAINED CF_SWIFT_NAME(wsCaptureWindow(_:));
__attribute__((nothrow)) void ca_ws_query_window_spaces(NSArray<NSNumber*>* windows, void (CF_NOESCAPE ^visitor)(CGWindowID window, CGWindowID parent, bool ordered_in, NSArray<NSNumber*>* spaces))
    NS_SWIFT_NAME(wsQueryWindowSpaces(_:visitor:));
__attribute__((nothrow)) int64_t ca_ws_permitted_front_count(void) CF_SWIFT_NAME(wsPermittedFrontCount());
__attribute__((nothrow)) CGError ca_ws_permitted_front_add(ProcessSerialNumber serial) CF_SWIFT_NAME(wsPermittedFrontAdd(_:));
__attribute__((nothrow)) CGError ca_ws_permitted_front_remove(ProcessSerialNumber serial) CF_SWIFT_NAME(wsPermittedFrontRemove(_:));

// --- [DISPLAY]

__attribute__((nothrow)) bool ca_resolve_cursor(NSArray<NSNumber*>* windows,
                                                void (CF_NOESCAPE ^on_system)(NSString* name),
                                                void (CF_NOESCAPE ^on_custom)(NSString* digest_base64, CGPoint hot_spot, CGSize size))
    NS_SWIFT_NAME(resolveCursor(windows:onSystem:onCustom:));
__attribute__((nothrow)) bool ca_images_changed(CGImageRef first, CGImageRef second, CGImageRef after) CF_SWIFT_NAME(imagesChanged(first:second:after:));
__attribute__((nothrow)) CGDirectDisplayID ca_display_for_rect(CGRect rect) CF_SWIFT_NAME(displayForRect(_:));
__attribute__((nothrow)) CATypographicBounds ca_line_typographic_bounds(CTLineRef line) CF_SWIFT_NAME(typographicBounds(of:));
__attribute__((nothrow)) void ca_enumerate_attributed_runs(NSAttributedString* string, void (CF_NOESCAPE ^visitor)(NSRange range, NSDictionary<NSAttributedStringKey, id>* attributes))
    NS_SWIFT_NAME(enumerateAttributedRuns(of:visitor:));

// --- [SECURITY]

__attribute__((nothrow)) OSStatus ca_code_self_signature(void (CF_NOESCAPE ^visitor)(NSData* requirement, NSData* unique)) NS_SWIFT_NAME(codeSelfSignature(_:));
__attribute__((nothrow)) OSStatus ca_code_static_identifier(NSURL* url, void (CF_NOESCAPE ^visitor)(NSString* _Nullable identifier)) NS_SWIFT_NAME(codeStaticIdentifier(at:visitor:));
__attribute__((nothrow)) int32_t ca_process_disclaim_and_exec(NSString* executable, NSArray<NSString*>* arguments) NS_SWIFT_NAME(processDisclaimAndExec(executable:arguments:));
__attribute__((nothrow)) pid_t ca_process_responsible_pid(pid_t pid) CF_SWIFT_NAME(processResponsiblePID(_:));
__attribute__((nothrow)) NSString* _Nullable ca_process_name(pid_t pid) NS_SWIFT_NAME(processName(of:));
__attribute__((nothrow)) bool ca_privacy_accessibility_trusted(bool prompt) CF_SWIFT_NAME(privacyAccessibilityTrusted(prompt:));
__attribute__((nothrow)) OSStatus ca_osa_copy_scripting_definition(NSURL* url, void (CF_NOESCAPE ^visitor)(NSData* _Nullable data)) NS_SWIFT_NAME(osaCopyScriptingDefinition(at:visitor:));

CAUTOMATION_EXTERN_C_END
