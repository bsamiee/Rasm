#pragma once

#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <Carbon/Carbon.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreText/CoreText.h>
#import <Foundation/Foundation.h>

#ifdef __cplusplus
#include <cstdint>
#else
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

typedef struct CAAXPIDResult {
    AXError error;
    pid_t pid;
} CAAXPIDResult CF_SWIFT_NAME(AXPIDResult);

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

typedef struct CATypographicBounds {
    double advance;
    CGFloat ascent;
    CGFloat descent;
    CGFloat leading;
} CATypographicBounds CF_SWIFT_NAME(TypographicBounds);

// --- [CONSTANTS] -----------------------------------------------------------------------

// --- [ATTRIBUTES]

extern const NSAccessibilityAttributeName ca_ax_value_increment_attribute NS_SWIFT_NAME(valueIncrement);
extern const NSAccessibilityAttributeName ca_ax_selected_text_marker_range_attribute NS_SWIFT_NAME(selectedTextMarkerRange);
extern const NSAccessibilityAttributeName ca_ax_aria_current_attribute NS_SWIFT_NAME(ariaCurrent);
extern const NSAccessibilityAttributeName ca_ax_aria_row_count_attribute NS_SWIFT_NAME(ariaRowCount);
extern const NSAccessibilityAttributeName ca_ax_dom_identifier_attribute NS_SWIFT_NAME(domIdentifier);
extern const NSAccessibilityAttributeName ca_ax_invalid_attribute NS_SWIFT_NAME(invalid);
extern const NSAccessibilityAttributeName ca_ax_loaded_attribute NS_SWIFT_NAME(loaded);
extern const NSAccessibilityAttributeName ca_ax_loading_progress_attribute NS_SWIFT_NAME(loadingProgress);
extern const NSAccessibilityAttributeName ca_ax_menu_item_cmd_char_attribute NS_SWIFT_NAME(menuItemCmdChar);
extern const NSAccessibilityAttributeName ca_ax_menu_item_cmd_glyph_attribute NS_SWIFT_NAME(menuItemCmdGlyph);
extern const NSAccessibilityAttributeName ca_ax_menu_item_cmd_modifiers_attribute NS_SWIFT_NAME(menuItemCmdModifiers);
extern const NSAccessibilityAttributeName ca_ax_menu_item_cmd_virtual_key_attribute NS_SWIFT_NAME(menuItemCmdVirtualKey);
extern const NSAccessibilityAttributeName ca_ax_menu_item_mark_char_attribute NS_SWIFT_NAME(menuItemMarkChar);
extern const NSAccessibilityAttributeName ca_ax_menu_item_primary_ui_element_attribute NS_SWIFT_NAME(menuItemPrimaryUIElement);
extern const NSAccessibilityAttributeName ca_ax_value_wraps_attribute NS_SWIFT_NAME(valueWraps);

// --- [ROLES]

extern const NSAccessibilityRole ca_ax_date_field_role NS_SWIFT_NAME(dateField);
extern const NSAccessibilityRole ca_ax_time_field_role NS_SWIFT_NAME(timeField);

// --- [SUBROLES]

extern const NSAccessibilitySubrole ca_ax_application_alert_dialog_subrole NS_SWIFT_NAME(applicationAlertDialog);
extern const NSAccessibilitySubrole ca_ax_application_dialog_subrole NS_SWIFT_NAME(applicationDialog);

// --- [NOTIFICATIONS]

extern const NSAccessibilityNotificationName ca_ax_menu_opened_notification NS_SWIFT_NAME(menuOpened);
extern const NSAccessibilityNotificationName ca_ax_menu_closed_notification NS_SWIFT_NAME(menuClosed);
extern const NSAccessibilityNotificationName ca_ax_menu_item_selected_notification NS_SWIFT_NAME(menuItemSelected);
extern const NSAccessibilityNotificationName ca_ax_element_busy_changed_notification NS_SWIFT_NAME(elementBusyChanged);
extern const NSAccessibilityNotificationName ca_ax_layout_complete_notification NS_SWIFT_NAME(layoutComplete);
extern const NSAccessibilityNotificationName ca_ax_load_complete_notification NS_SWIFT_NAME(loadComplete);

// --- [PARAMETERIZED_ATTRIBUTES]

extern const NSAccessibilityParameterizedAttributeName ca_ax_text_marker_range_for_ui_element_parameterized_attribute NS_SWIFT_NAME(textMarkerRangeForUIElement);
extern const NSAccessibilityParameterizedAttributeName ca_ax_index_for_text_marker_parameterized_attribute NS_SWIFT_NAME(indexForTextMarker);
extern const NSAccessibilityParameterizedAttributeName ca_ax_text_marker_for_index_parameterized_attribute NS_SWIFT_NAME(textMarkerForIndex);

CAUTOMATION_EXTERN_C_END

NS_ASSUME_NONNULL_BEGIN

// --- [MODELS] --------------------------------------------------------------------------

// --- [ACCESSIBILITY]

NS_SWIFT_SENDABLE
NS_SWIFT_NAME(AXNamesResult)
@interface CAAXNamesResult : NSObject
@property (nonatomic, readonly, copy) NSArray<NSString*>* names;
@property (nonatomic, readonly) AXError error;
- (instancetype)init NS_UNAVAILABLE;
@end

NS_SWIFT_SENDABLE
NS_SWIFT_NAME(AXTextResult)
@interface CAAXTextResult : NSObject
@property (nonatomic, readonly, copy, nullable) NSString* text;
@property (nonatomic, readonly) AXError error;
- (instancetype)init NS_UNAVAILABLE;
@end

NS_SWIFT_NAME(AXObjectResult)
@interface CAAXObjectResult : NSObject
@property (nonatomic, readonly, nullable) id value;
@property (nonatomic, readonly) AXError error;
- (instancetype)init NS_UNAVAILABLE;
@end

NS_SWIFT_NAME(AXValuesResult)
@interface CAAXValuesResult : NSObject
@property (nonatomic, readonly, copy) NSArray<id>* values;
@property (nonatomic, readonly) AXError error;
- (instancetype)init NS_UNAVAILABLE;
@end

NS_SWIFT_NAME(AXAttributeBatch)
@interface CAAXAttributeBatch : NSObject
@property (nonatomic, readonly, copy) NSArray<NSAccessibilityAttributeName>* attributes;
@property (nonatomic, readonly, copy) NSArray<id>* values;
@property (nonatomic, readonly) AXError error;
- (instancetype)init NS_UNAVAILABLE;
@end

NS_SWIFT_NAME(AXElementResult)
@interface CAAXElementResult : NSObject
@property (nonatomic, readonly, nullable) AXUIElementRef element;
@property (nonatomic, readonly) AXError error;
- (instancetype)init NS_UNAVAILABLE;
@end

// --- [KEYBOARD]

NS_SWIFT_SENDABLE
NS_SWIFT_NAME(KeystrokeMapping)
@interface CAKeystrokeMapping : NSObject
@property (nonatomic, readonly, copy) NSString* text;
@property (nonatomic, readonly) uint64_t eventFlags;
@property (nonatomic, readonly) uint64_t leadEventFlags;
@property (nonatomic, readonly) uint16_t keyCode;
@property (nonatomic, readonly) uint16_t leadKeyCode;
@property (nonatomic, readonly) BOOL hasLeadStroke;
@property (nonatomic, readonly) BOOL requiresCommand;
- (instancetype)init NS_UNAVAILABLE;
@end

NS_SWIFT_SENDABLE
NS_SWIFT_NAME(SymbolicHotKey)
@interface CASymbolicHotKey : NSObject
@property (nonatomic, readonly) int32_t keyCode;
@property (nonatomic, readonly) uint32_t modifiers;
@property (nonatomic, readonly) BOOL enabled;
- (instancetype)init NS_UNAVAILABLE;
@end

NS_SWIFT_SENDABLE
NS_SWIFT_NAME(SymbolicHotKeysResult)
@interface CASymbolicHotKeysResult : NSObject
@property (nonatomic, readonly, copy) NSArray<CASymbolicHotKey*>* hotKeys;
@property (nonatomic, readonly) OSStatus status;
- (instancetype)init NS_UNAVAILABLE;
@end

// --- [DISPLAY]

NS_SWIFT_NAME(StandardCursor)
@interface CAStandardCursor : NSObject
@property (nonatomic, readonly, copy) NSString* name;
@property (nonatomic, readonly) NSCursor* cursor;
- (instancetype)init NS_UNAVAILABLE;
@end

NS_SWIFT_NAME(AttributedRun)
@interface CAAttributedRun : NSObject
@property (nonatomic, readonly) NSRange range;
@property (nonatomic, readonly, copy) NSDictionary<NSAttributedStringKey, id>* attributes;
- (instancetype)init NS_UNAVAILABLE;
@end

// --- [SERVICES] ------------------------------------------------------------------------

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
NS_SWIFT_NAME(CKeyboardLayout)
@interface CAKeyboardLayout : NSObject
@property (nonatomic, readonly, copy, nullable) NSString* sourceID;
@property (nonatomic, readonly, copy) NSArray<CAKeystrokeMapping*>* mappings;
+ (nullable NSString*)currentSourceID;
+ (instancetype)currentForKeyboardType:(uint32_t)keyboard_type;
- (instancetype)init NS_UNAVAILABLE;
@end

NS_ASSUME_NONNULL_END

CAUTOMATION_EXTERN_C_BEGIN

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ACCESSIBILITY]

__attribute__((nothrow)) CAAXPIDResult ca_ax_pid(AXUIElementRef element) CF_SWIFT_NAME(axPID(of:));
__attribute__((nothrow)) CAAXBoolResult ca_ax_is_attribute_settable(AXUIElementRef element, NSAccessibilityAttributeName attribute) NS_SWIFT_NAME(axIsAttributeSettable(_:attribute:));
__attribute__((nothrow)) CAAXCountResult ca_ax_attribute_value_count(AXUIElementRef element, NSAccessibilityAttributeName attribute) NS_SWIFT_NAME(axAttributeValueCount(_:attribute:));
__attribute__((nothrow)) CAAXAttributeBatch* ca_ax_copy_all_attributes(AXUIElementRef element, NSArray<NSAccessibilityAttributeName>* excluded) NS_SWIFT_NAME(axAllAttributes(of:excluding:));
__attribute__((nothrow)) CAAXValuesResult* ca_ax_copy_multiple_attribute_values(AXUIElementRef element, NSArray<NSAccessibilityAttributeName>* attributes, AXCopyMultipleAttributeOptions options)
    NS_SWIFT_NAME(axAttributeValues(of:attributes:options:));
__attribute__((nothrow)) CAAXObjectResult* ca_ax_copy_attribute_value(AXUIElementRef element, NSAccessibilityAttributeName attribute) NS_SWIFT_NAME(axAttributeValue(of:attribute:));
__attribute__((nothrow)) CAAXValuesResult* ca_ax_copy_attribute_values(AXUIElementRef element, NSAccessibilityAttributeName attribute, int64_t index, int64_t max_values)
    NS_SWIFT_NAME(axAttributeValues(of:attribute:index:maxValues:));
__attribute__((nothrow)) CAAXNamesResult* ca_ax_copy_action_names(AXUIElementRef element) NS_SWIFT_NAME(axActionNames(of:));
__attribute__((nothrow)) CAAXTextResult* ca_ax_copy_action_description(AXUIElementRef element, NSAccessibilityActionName action) NS_SWIFT_NAME(axActionDescription(of:action:));
__attribute__((nothrow)) CAAXNamesResult* ca_ax_copy_parameterized_attribute_names(AXUIElementRef element) NS_SWIFT_NAME(axParameterizedAttributeNames(of:));
__attribute__((nothrow)) CAAXObjectResult* ca_ax_copy_parameterized_attribute_value(AXUIElementRef element, NSAccessibilityParameterizedAttributeName attribute, id parameter)
    NS_SWIFT_NAME(axParameterizedAttributeValue(of:attribute:parameter:));
__attribute__((nothrow)) CAAXElementResult* ca_ax_copy_element_at_position(AXUIElementRef element, float pos_x, float pos_y) NS_SWIFT_NAME(axElementAtPosition(of:x:y:));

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

// --- [INPUT_AND_DISPLAY]

__attribute__((nothrow)) CASymbolicHotKeysResult* ca_copy_symbolic_hot_keys(void) NS_SWIFT_NAME(copySymbolicHotKeys());
__attribute__((nothrow)) NSArray<CAStandardCursor*>* ca_standard_cursors(void) NS_SWIFT_NAME(standardCursors());
__attribute__((nothrow)) CGDirectDisplayID ca_display_for_rect(CGRect rect) CF_SWIFT_NAME(displayForRect(_:));
__attribute__((nothrow)) CATypographicBounds ca_line_typographic_bounds(CTLineRef line) CF_SWIFT_NAME(typographicBounds(of:));
__attribute__((nothrow)) NSArray<CAAttributedRun*>* ca_attributed_runs(NSAttributedString* string) NS_SWIFT_NAME(attributedRuns(of:));

CAUTOMATION_EXTERN_C_END
