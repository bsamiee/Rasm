#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <Carbon/Carbon.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreText/CoreText.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct {
    AXError error;
    pid_t pid;
} CAAXPIDResult CF_SWIFT_NAME(AXPIDResult);

typedef struct {
    AXError error;
    bool value;
} CAAXBoolResult CF_SWIFT_NAME(AXBoolResult);

typedef struct {
    AXError error;
    CFIndex count;
} CAAXCountResult CF_SWIFT_NAME(AXCountResult);

typedef struct {
    bool ok;
    CGPoint value;
} CAAXPointResult CF_SWIFT_NAME(AXPointResult);

typedef struct {
    bool ok;
    CGSize value;
} CAAXSizeResult CF_SWIFT_NAME(AXSizeResult);

typedef struct {
    bool ok;
    CGRect value;
} CAAXRectResult CF_SWIFT_NAME(AXRectResult);

typedef struct {
    bool ok;
    CFRange value;
} CAAXRangeResult CF_SWIFT_NAME(AXRangeResult);

typedef struct {
    bool ok;
    AXError value;
} CAAXErrorResult CF_SWIFT_NAME(AXErrorResult);

typedef struct {
    double advance;
    CGFloat ascent;
    CGFloat descent;
    CGFloat leading;
} CATypographicBounds CF_SWIFT_NAME(TypographicBounds);

// --- [CONSTANTS] -----------------------------------------------------------------------

extern const NSAccessibilityAttributeName CAAXValueIncrementAttribute NS_SWIFT_NAME(valueIncrement);
extern const NSAccessibilityAttributeName CAAXSelectedTextMarkerRangeAttribute NS_SWIFT_NAME(selectedTextMarkerRange);
extern const NSAccessibilityAttributeName CAAXARIACurrentAttribute NS_SWIFT_NAME(ariaCurrent);
extern const NSAccessibilityAttributeName CAAXARIARowCountAttribute NS_SWIFT_NAME(ariaRowCount);
extern const NSAccessibilityAttributeName CAAXDOMIdentifierAttribute NS_SWIFT_NAME(domIdentifier);
extern const NSAccessibilityAttributeName CAAXInvalidAttribute NS_SWIFT_NAME(invalid);
extern const NSAccessibilityAttributeName CAAXLoadedAttribute NS_SWIFT_NAME(loaded);
extern const NSAccessibilityAttributeName CAAXLoadingProgressAttribute NS_SWIFT_NAME(loadingProgress);
extern const NSAccessibilityAttributeName CAAXMenuItemCmdCharAttribute NS_SWIFT_NAME(menuItemCmdChar);
extern const NSAccessibilityAttributeName CAAXMenuItemCmdGlyphAttribute NS_SWIFT_NAME(menuItemCmdGlyph);
extern const NSAccessibilityAttributeName CAAXMenuItemCmdModifiersAttribute NS_SWIFT_NAME(menuItemCmdModifiers);
extern const NSAccessibilityAttributeName CAAXMenuItemCmdVirtualKeyAttribute NS_SWIFT_NAME(menuItemCmdVirtualKey);
extern const NSAccessibilityAttributeName CAAXMenuItemMarkCharAttribute NS_SWIFT_NAME(menuItemMarkChar);
extern const NSAccessibilityAttributeName CAAXMenuItemPrimaryUIElementAttribute NS_SWIFT_NAME(menuItemPrimaryUIElement);
extern const NSAccessibilityAttributeName CAAXValueWrapsAttribute NS_SWIFT_NAME(valueWraps);

extern const NSAccessibilityRole CAAXDateFieldRole NS_SWIFT_NAME(dateField);
extern const NSAccessibilityRole CAAXTimeFieldRole NS_SWIFT_NAME(timeField);

extern const NSAccessibilitySubrole CAAXApplicationAlertDialogSubrole NS_SWIFT_NAME(applicationAlertDialog);
extern const NSAccessibilitySubrole CAAXApplicationDialogSubrole NS_SWIFT_NAME(applicationDialog);

extern const NSAccessibilityNotificationName CAAXMenuOpenedNotification NS_SWIFT_NAME(menuOpened);
extern const NSAccessibilityNotificationName CAAXMenuClosedNotification NS_SWIFT_NAME(menuClosed);
extern const NSAccessibilityNotificationName CAAXMenuItemSelectedNotification NS_SWIFT_NAME(menuItemSelected);
extern const NSAccessibilityNotificationName CAAXElementBusyChangedNotification NS_SWIFT_NAME(elementBusyChanged);
extern const NSAccessibilityNotificationName CAAXLayoutCompleteNotification NS_SWIFT_NAME(layoutComplete);
extern const NSAccessibilityNotificationName CAAXLoadCompleteNotification NS_SWIFT_NAME(loadComplete);

extern const NSAccessibilityParameterizedAttributeName CAAXTextMarkerRangeForUIElementParameterizedAttribute NS_SWIFT_NAME(textMarkerRangeForUIElement);
extern const NSAccessibilityParameterizedAttributeName CAAXIndexForTextMarkerParameterizedAttribute NS_SWIFT_NAME(indexForTextMarker);
extern const NSAccessibilityParameterizedAttributeName CAAXTextMarkerForIndexParameterizedAttribute NS_SWIFT_NAME(textMarkerForIndex);

// --- [SERVICES] ------------------------------------------------------------------------

NS_SWIFT_SENDABLE
NS_SWIFT_NAME(AXNotificationObserver)
@interface CAAXObserver : NSObject
@property (nonatomic, readonly) AXError status;
- (instancetype)initWithPID:(pid_t)pid
                    handler:(void (^NS_SWIFT_SENDABLE)(AXUIElementRef element,
                                                       NSAccessibilityNotificationName notification,
                                                       NSDictionary<NSString*, id>* userInfo))handler NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
- (AXError)addNotification:(NSAccessibilityNotificationName)notification forElement:(AXUIElementRef)element;
- (AXError)removeNotification:(NSAccessibilityNotificationName)notification forElement:(AXUIElementRef)element;
- (void)startOnMainRunLoop;
- (void)invalidate;
@end

NS_SWIFT_NAME(CKeyboardLayout)
@interface CAKeyboardLayout : NSObject
@property (nonatomic, readonly, nullable) NSString* sourceID;
@property (nonatomic, readonly) uint16_t keyTableSize;
+ (instancetype)currentForKeyboardType:(uint32_t)keyboardType;
- (BOOL)translateKeyCode:(uint16_t)keyCode
           modifierState:(uint32_t)state
            deadKeyState:(uint32_t)deadKeyState
                 handler:(void (CF_NOESCAPE ^)(NSString* text, uint32_t nextDeadKeyState))handler;
@end

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ACCESSIBILITY]

CAAXPIDResult CAAXGetPID(AXUIElementRef element) CF_SWIFT_NAME(axPID(of:));
AXError CAAXCopyAttributeNames(AXUIElementRef element, void (CF_NOESCAPE ^handler)(NSArray<NSString*>* names)) NS_SWIFT_NAME(axCopyAttributeNames(_:handler:));
AXError CAAXCopyMultipleAttributeValues(AXUIElementRef element,
                                        NSArray<NSString*>* attributes,
                                        AXCopyMultipleAttributeOptions options,
                                        void (CF_NOESCAPE ^handler)(NSArray* values)) NS_SWIFT_NAME(axCopyMultipleAttributeValues(_:attributes:options:handler:));
AXError CAAXCopyAttributeValue(AXUIElementRef element, NSAccessibilityAttributeName attribute, void (CF_NOESCAPE ^handler)(id value)) NS_SWIFT_NAME(axCopyAttributeValue(_:attribute:handler:));
AXError CAAXCopyAttributeValues(AXUIElementRef element,
                                NSAccessibilityAttributeName attribute,
                                CFIndex index,
                                CFIndex maxValues,
                                void (CF_NOESCAPE ^handler)(NSArray* values)) NS_SWIFT_NAME(axCopyAttributeValues(_:attribute:index:maxValues:handler:));
AXError CAAXCopyActionNames(AXUIElementRef element, void (CF_NOESCAPE ^handler)(NSArray<NSString*>* names)) NS_SWIFT_NAME(axCopyActionNames(_:handler:));
AXError CAAXCopyActionDescription(AXUIElementRef element, NSAccessibilityActionName action, void (CF_NOESCAPE ^handler)(NSString* text)) NS_SWIFT_NAME(axCopyActionDescription(_:action:handler:));
CAAXBoolResult CAAXIsAttributeSettable(AXUIElementRef element, NSAccessibilityAttributeName attribute) NS_SWIFT_NAME(axIsAttributeSettable(_:attribute:));
CAAXCountResult CAAXGetAttributeValueCount(AXUIElementRef element, NSAccessibilityAttributeName attribute) NS_SWIFT_NAME(axAttributeValueCount(_:attribute:));
AXError CAAXCopyParameterizedAttributeNames(AXUIElementRef element, void (CF_NOESCAPE ^handler)(NSArray<NSString*>* names)) NS_SWIFT_NAME(axCopyParameterizedAttributeNames(_:handler:));
AXError CAAXCopyParameterizedAttributeValue(AXUIElementRef element,
                                            NSAccessibilityParameterizedAttributeName attribute,
                                            id parameter,
                                            void (CF_NOESCAPE ^handler)(id value)) NS_SWIFT_NAME(axCopyParameterizedAttributeValue(_:attribute:parameter:handler:));
AXError CAAXSetAttributeValue(AXUIElementRef element, NSAccessibilityAttributeName attribute, id value) NS_SWIFT_NAME(axSetAttributeValue(_:attribute:value:));
AXError CAAXPerformAction(AXUIElementRef element, NSAccessibilityActionName action) NS_SWIFT_NAME(axPerformAction(_:action:));
AXError CAAXCopyElementAtPosition(AXUIElementRef element, float x, float y, void (CF_NOESCAPE ^handler)(AXUIElementRef found)) NS_SWIFT_NAME(axCopyElementAtPosition(_:x:y:handler:));
AXError CAAXSetMessagingTimeout(AXUIElementRef element, float timeoutInSeconds) NS_SWIFT_NAME(axSetMessagingTimeout(_:seconds:));

// --- [VALUES]

AXValueRef _Nullable CAAXValueFromPoint(CGPoint value) CF_RETURNS_RETAINED CF_SWIFT_NAME(axValue(point:));
AXValueRef _Nullable CAAXValueFromSize(CGSize value) CF_RETURNS_RETAINED CF_SWIFT_NAME(axValue(size:));
AXValueRef _Nullable CAAXValueFromRect(CGRect value) CF_RETURNS_RETAINED CF_SWIFT_NAME(axValue(rect:));
AXValueRef _Nullable CAAXValueFromRange(CFRange value) CF_RETURNS_RETAINED CF_SWIFT_NAME(axValue(range:));
CAAXPointResult CAAXValueGetPoint(AXValueRef value) CF_SWIFT_NAME(axPoint(from:));
CAAXSizeResult CAAXValueGetSize(AXValueRef value) CF_SWIFT_NAME(axSize(from:));
CAAXRectResult CAAXValueGetRect(AXValueRef value) CF_SWIFT_NAME(axRect(from:));
CAAXRangeResult CAAXValueGetRange(AXValueRef value) CF_SWIFT_NAME(axRange(from:));
CAAXErrorResult CAAXValueGetError(AXValueRef value) CF_SWIFT_NAME(axError(from:));
AXUIElementRef _Nullable CACastAXUIElement(id value) CF_RETURNS_RETAINED CF_SWIFT_NAME(castAXUIElement(_:));
AXValueRef _Nullable CACastAXValue(id value) CF_RETURNS_RETAINED CF_SWIFT_NAME(castAXValue(_:));
CGColorRef _Nullable CACastCGColor(id value) CF_RETURNS_RETAINED CF_SWIFT_NAME(castCGColor(_:));
AXTextMarkerRangeRef _Nullable CACastAXTextMarkerRange(id value) CF_RETURNS_RETAINED CF_SWIFT_NAME(castAXTextMarkerRange(_:));
AXTextMarkerRef _Nullable CACastAXTextMarker(id value) CF_RETURNS_RETAINED CF_SWIFT_NAME(castAXTextMarker(_:));
NSURL* CAFilePathURL(NSURL* url) NS_SWIFT_NAME(filePathURL(for:));

// --- [INPUT_AND_DISPLAY]

OSStatus CACopySymbolicHotKeys(void (CF_NOESCAPE ^handler)(NSArray<NSDictionary<NSString*, id>*>* rows)) NS_SWIFT_NAME(copySymbolicHotKeys(handler:));
void CAEnumerateStandardCursors(void (CF_NOESCAPE ^handler)(NSString* name, NSCursor* cursor)) NS_SWIFT_NAME(enumerateStandardCursors(handler:));
CGDirectDisplayID CADisplayForRect(CGRect rect) CF_SWIFT_NAME(displayForRect(_:));
CATypographicBounds CALineTypographicBounds(CTLineRef line) CF_SWIFT_NAME(typographicBounds(of:));
void CAEnumerateAttributedString(NSAttributedString* string, void (CF_NOESCAPE ^handler)(NSDictionary<NSAttributedStringKey, id>* attributes, NSRange range))
    NS_SWIFT_NAME(enumerateAttributedString(_:handler:));

NS_ASSUME_NONNULL_END
