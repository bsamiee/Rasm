#import "CAutomation.h"
#import <objc/message.h>
#import <objc/runtime.h>
#import <os/lock.h>

// --- [CONSTANTS] -----------------------------------------------------------------------

const NSAccessibilityAttributeName CAAXValueIncrementAttribute = (__bridge NSAccessibilityAttributeName)kAXValueIncrementAttribute;
const NSAccessibilityAttributeName CAAXSelectedTextMarkerRangeAttribute = (__bridge NSAccessibilityAttributeName)kAXSelectedTextMarkerRangeAttribute;
const NSAccessibilityAttributeName CAAXARIACurrentAttribute = (__bridge NSAccessibilityAttributeName)kAXARIACurrentAttribute;
const NSAccessibilityAttributeName CAAXARIARowCountAttribute = (__bridge NSAccessibilityAttributeName)kAXARIARowCountAttribute;
const NSAccessibilityAttributeName CAAXDOMIdentifierAttribute = (__bridge NSAccessibilityAttributeName)kAXDOMIdentifierAttribute;
const NSAccessibilityAttributeName CAAXInvalidAttribute = (__bridge NSAccessibilityAttributeName)kAXInvalidAttribute;
const NSAccessibilityAttributeName CAAXLoadedAttribute = (__bridge NSAccessibilityAttributeName)kAXLoadedAttribute;
const NSAccessibilityAttributeName CAAXLoadingProgressAttribute = (__bridge NSAccessibilityAttributeName)kAXLoadingProgressAttribute;
const NSAccessibilityAttributeName CAAXMenuItemCmdCharAttribute = (__bridge NSAccessibilityAttributeName)kAXMenuItemCmdCharAttribute;
const NSAccessibilityAttributeName CAAXMenuItemCmdGlyphAttribute = (__bridge NSAccessibilityAttributeName)kAXMenuItemCmdGlyphAttribute;
const NSAccessibilityAttributeName CAAXMenuItemCmdModifiersAttribute = (__bridge NSAccessibilityAttributeName)kAXMenuItemCmdModifiersAttribute;
const NSAccessibilityAttributeName CAAXMenuItemCmdVirtualKeyAttribute = (__bridge NSAccessibilityAttributeName)kAXMenuItemCmdVirtualKeyAttribute;
const NSAccessibilityAttributeName CAAXMenuItemMarkCharAttribute = (__bridge NSAccessibilityAttributeName)kAXMenuItemMarkCharAttribute;
const NSAccessibilityAttributeName CAAXMenuItemPrimaryUIElementAttribute = (__bridge NSAccessibilityAttributeName)kAXMenuItemPrimaryUIElementAttribute;
const NSAccessibilityAttributeName CAAXValueWrapsAttribute = (__bridge NSAccessibilityAttributeName)kAXValueWrapsAttribute;

const NSAccessibilityRole CAAXDateFieldRole = (__bridge NSAccessibilityRole)kAXDateFieldRole;
const NSAccessibilityRole CAAXTimeFieldRole = (__bridge NSAccessibilityRole)kAXTimeFieldRole;

const NSAccessibilitySubrole CAAXApplicationAlertDialogSubrole = (__bridge NSAccessibilitySubrole)kAXApplicationAlertDialogSubrole;
const NSAccessibilitySubrole CAAXApplicationDialogSubrole = (__bridge NSAccessibilitySubrole)kAXApplicationDialogSubrole;

const NSAccessibilityNotificationName CAAXMenuOpenedNotification = (__bridge NSAccessibilityNotificationName)kAXMenuOpenedNotification;
const NSAccessibilityNotificationName CAAXMenuClosedNotification = (__bridge NSAccessibilityNotificationName)kAXMenuClosedNotification;
const NSAccessibilityNotificationName CAAXMenuItemSelectedNotification = (__bridge NSAccessibilityNotificationName)kAXMenuItemSelectedNotification;
const NSAccessibilityNotificationName CAAXElementBusyChangedNotification = (__bridge NSAccessibilityNotificationName)kAXElementBusyChangedNotification;
const NSAccessibilityNotificationName CAAXLayoutCompleteNotification = (__bridge NSAccessibilityNotificationName)kAXLayoutCompleteNotification;
const NSAccessibilityNotificationName CAAXLoadCompleteNotification = (__bridge NSAccessibilityNotificationName)kAXLoadCompleteNotification;

const NSAccessibilityParameterizedAttributeName CAAXTextMarkerRangeForUIElementParameterizedAttribute =
    (__bridge NSAccessibilityParameterizedAttributeName)kAXTextMarkerRangeForUIElementParameterizedAttribute;
const NSAccessibilityParameterizedAttributeName CAAXIndexForTextMarkerParameterizedAttribute =
    (__bridge NSAccessibilityParameterizedAttributeName)kAXIndexForTextMarkerParameterizedAttribute;
const NSAccessibilityParameterizedAttributeName CAAXTextMarkerForIndexParameterizedAttribute =
    (__bridge NSAccessibilityParameterizedAttributeName)kAXTextMarkerForIndexParameterizedAttribute;

// --- [SERVICES] ------------------------------------------------------------------------

typedef void (^CAAXObserverHandler)(AXUIElementRef element, NSAccessibilityNotificationName notification, NSDictionary<NSString*, id>* userInfo);

@implementation CAAXObserver {
    os_unfair_lock _lock;
    AXObserverRef _Nullable _observer;
    CAAXObserverHandler _Nullable _handler;
    BOOL _started;
    BOOL _invalidated;
    CAAXObserver* _Nullable _runLoopRetain;
}

static void CAAXObserverTrampoline(AXObserverRef _Nonnull observer,
                                   AXUIElementRef _Nonnull element,
                                   CFStringRef _Nonnull notification,
                                   CFDictionaryRef _Nullable info,
                                   void* _Nullable refcon) {
    (void)observer;
    if (!refcon) { return; }
    CAAXObserver* self = (__bridge CAAXObserver*)refcon;
    os_unfair_lock_lock(&self->_lock);
    CAAXObserverHandler handler = self->_invalidated ? nil : self->_handler;
    os_unfair_lock_unlock(&self->_lock);
    if (!handler) { return; }
    NSDictionary<NSString*, id>* userInfo = info ? (__bridge NSDictionary<NSString*, id>*)info : @{};
    handler(element, (__bridge NSAccessibilityNotificationName)notification, userInfo);
}

- (instancetype)initWithPID:(pid_t)pid handler:(CAAXObserverHandler)handler {
    self = [super init];
    if (!self) { return nil; }
    _lock = OS_UNFAIR_LOCK_INIT;
    _handler = [handler copy];
    AXObserverRef created = NULL;
    _status = AXObserverCreateWithInfoCallback(pid, CAAXObserverTrampoline, &created);
    if (_status == kAXErrorSuccess) {
        _observer = created;
    } else if (created) {
        CFRelease(created);
    }
    return self;
}

- (void)dealloc {
    if (_observer) {
        CFRelease(_observer);
        _observer = NULL;
    }
}

- (AXError)addNotification:(NSAccessibilityNotificationName)notification forElement:(AXUIElementRef)element {
    os_unfair_lock_lock(&_lock);
    AXObserverRef observer = _invalidated ? NULL : _observer;
    AXError status = _status;
    os_unfair_lock_unlock(&_lock);
    if (!observer) { return status == kAXErrorSuccess ? kAXErrorInvalidUIElementObserver : status; }
    return AXObserverAddNotification(observer, element, (__bridge CFStringRef)notification, (__bridge void*)self);
}

- (AXError)removeNotification:(NSAccessibilityNotificationName)notification forElement:(AXUIElementRef)element {
    os_unfair_lock_lock(&_lock);
    AXObserverRef observer = _observer;
    AXError status = _status;
    os_unfair_lock_unlock(&_lock);
    if (!observer) { return status == kAXErrorSuccess ? kAXErrorInvalidUIElementObserver : status; }
    return AXObserverRemoveNotification(observer, element, (__bridge CFStringRef)notification);
}

- (void)startOnMainRunLoop {
    os_unfair_lock_lock(&_lock);
    if (_invalidated || _started || !_observer) {
        os_unfair_lock_unlock(&_lock);
        return;
    }
    _started = YES;
    _runLoopRetain = self;
    AXObserverRef observer = _observer;
    os_unfair_lock_unlock(&_lock);
    CFRunLoopSourceRef source = AXObserverGetRunLoopSource(observer);
    dispatch_block_t attach = ^{
        os_unfair_lock_lock(&self->_lock);
        BOOL active = !self->_invalidated;
        os_unfair_lock_unlock(&self->_lock);
        if (active) { CFRunLoopAddSource(CFRunLoopGetMain(), source, kCFRunLoopCommonModes); }
    };
    if ([NSThread isMainThread]) {
        attach();
    } else {
        dispatch_async(dispatch_get_main_queue(), attach);
    }
}

- (void)invalidate {
    os_unfair_lock_lock(&_lock);
    if (_invalidated) {
        os_unfair_lock_unlock(&_lock);
        return;
    }
    _invalidated = YES;
    _handler = nil;
    BOOL wasStarted = _started;
    AXObserverRef observer = _observer;
    os_unfair_lock_unlock(&_lock);
    if (!wasStarted || !observer) { return; }
    CFRunLoopSourceRef source = AXObserverGetRunLoopSource(observer);
    dispatch_block_t detach = ^{
        CFRunLoopRemoveSource(CFRunLoopGetMain(), source, kCFRunLoopCommonModes);
        os_unfair_lock_lock(&self->_lock);
        self->_runLoopRetain = nil;
        os_unfair_lock_unlock(&self->_lock);
    };
    if ([NSThread isMainThread]) {
        detach();
    } else {
        dispatch_async(dispatch_get_main_queue(), detach);
    }
}

@end

@implementation CAKeyboardLayout {
    NSData* _Nullable _layoutData;
    uint32_t _keyboardType;
}

+ (instancetype)currentForKeyboardType:(uint32_t)keyboardType {
    return [[self alloc] initForKeyboardType:keyboardType];
}

- (instancetype)initForKeyboardType:(uint32_t)keyboardType {
    self = [super init];
    if (!self) { return nil; }
    _keyboardType = keyboardType;
    TISInputSourceRef source = TISCopyCurrentKeyboardLayoutInputSource();
    if (!source) { return self; }
    CFStringRef sourceID = (CFStringRef)TISGetInputSourceProperty(source, kTISPropertyInputSourceID);
    if (sourceID) { _sourceID = [(__bridge NSString*)sourceID copy]; }
    CFDataRef data = (CFDataRef)TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData);
    if (data) {
        _layoutData = [(__bridge NSData*)data copy];
        if (_layoutData.length >= sizeof(UCKeyboardLayout)) {
            const UCKeyboardLayout* uchr = (const UCKeyboardLayout*)_layoutData.bytes;
            const UCKeyboardTypeHeader* matched = NULL;
            for (UInt32 i = 0; i < uchr->keyboardTypeCount; i++) {
                const UCKeyboardTypeHeader* header = &uchr->keyboardTypeList[i];
                if (header->keyboardTypeFirst <= keyboardType && keyboardType <= header->keyboardTypeLast) {
                    matched = header;
                    break;
                }
            }
            if (!matched && uchr->keyboardTypeCount > 0) { matched = &uchr->keyboardTypeList[0]; }
            if (matched && matched->keyToCharTableIndexOffset + sizeof(UCKeyToCharTableIndex) <= _layoutData.length) {
                UCKeyToCharTableIndex index;
                memcpy(&index, (const uint8_t*)uchr + matched->keyToCharTableIndexOffset, sizeof(index));
                _keyTableSize = (uint16_t)index.keyToCharTableSize;
            }
        }
    }
    CFRelease(source);
    return self;
}

- (BOOL)translateKeyCode:(uint16_t)keyCode
           modifierState:(uint32_t)state
            deadKeyState:(uint32_t)deadKeyState
                 handler:(void (CF_NOESCAPE ^)(NSString* text, uint32_t nextDeadKeyState))handler {
    if (!_layoutData || _layoutData.length < sizeof(UCKeyboardLayout)) { return NO; }
    const UCKeyboardLayout* uchr = (const UCKeyboardLayout*)_layoutData.bytes;
    UniChar chars[255];
    UniCharCount length = 0;
    UInt32 nextDead = deadKeyState;
    OSStatus status = UCKeyTranslate(uchr, keyCode, kUCKeyActionDown, state, _keyboardType, 0, &nextDead, 255, &length, chars);
    if (status != noErr) { return NO; }
    NSString* text = [[NSString alloc] initWithCharacters:chars length:length];
    handler(text, nextDead);
    return YES;
}

@end

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ACCESSIBILITY]

CAAXPIDResult CAAXGetPID(AXUIElementRef element) {
    pid_t pid = 0;
    AXError error = AXUIElementGetPid(element, &pid);
    return (CAAXPIDResult){ .error = error, .pid = pid };
}

AXError CAAXCopyAttributeNames(AXUIElementRef element, void (CF_NOESCAPE ^handler)(NSArray<NSString*>* names)) {
    CFArrayRef names = NULL;
    AXError error = AXUIElementCopyAttributeNames(element, &names);
    if (error == kAXErrorSuccess && names) { handler((__bridge NSArray<NSString*>*)names); }
    if (names) { CFRelease(names); }
    return error;
}

AXError CAAXCopyMultipleAttributeValues(AXUIElementRef element,
                                        NSArray<NSString*>* attributes,
                                        AXCopyMultipleAttributeOptions options,
                                        void (CF_NOESCAPE ^handler)(NSArray* values)) {
    CFArrayRef values = NULL;
    AXError error = AXUIElementCopyMultipleAttributeValues(element, (__bridge CFArrayRef)attributes, options, &values);
    if (error == kAXErrorSuccess && values) { handler((__bridge NSArray*)values); }
    if (values) { CFRelease(values); }
    return error;
}

AXError CAAXCopyAttributeValue(AXUIElementRef element, NSAccessibilityAttributeName attribute, void (CF_NOESCAPE ^handler)(id value)) {
    CFTypeRef value = NULL;
    AXError error = AXUIElementCopyAttributeValue(element, (__bridge CFStringRef)attribute, &value);
    if (error == kAXErrorSuccess && value) { handler((__bridge id)value); }
    if (value) { CFRelease(value); }
    return error;
}

AXError CAAXCopyAttributeValues(AXUIElementRef element,
                                NSAccessibilityAttributeName attribute,
                                CFIndex index,
                                CFIndex maxValues,
                                void (CF_NOESCAPE ^handler)(NSArray* values)) {
    CFArrayRef values = NULL;
    AXError error = AXUIElementCopyAttributeValues(element, (__bridge CFStringRef)attribute, index, maxValues, &values);
    if (error == kAXErrorSuccess && values) { handler((__bridge NSArray*)values); }
    if (values) { CFRelease(values); }
    return error;
}

AXError CAAXCopyActionNames(AXUIElementRef element, void (CF_NOESCAPE ^handler)(NSArray<NSString*>* names)) {
    CFArrayRef names = NULL;
    AXError error = AXUIElementCopyActionNames(element, &names);
    if (error == kAXErrorSuccess && names) { handler((__bridge NSArray<NSString*>*)names); }
    if (names) { CFRelease(names); }
    return error;
}

AXError CAAXCopyActionDescription(AXUIElementRef element, NSAccessibilityActionName action, void (CF_NOESCAPE ^handler)(NSString* text)) {
    CFStringRef text = NULL;
    AXError error = AXUIElementCopyActionDescription(element, (__bridge CFStringRef)action, &text);
    if (error == kAXErrorSuccess && text) { handler((__bridge NSString*)text); }
    if (text) { CFRelease(text); }
    return error;
}

CAAXBoolResult CAAXIsAttributeSettable(AXUIElementRef element, NSAccessibilityAttributeName attribute) {
    Boolean settable = false;
    AXError error = AXUIElementIsAttributeSettable(element, (__bridge CFStringRef)attribute, &settable);
    return (CAAXBoolResult){ .error = error, .value = (bool)settable };
}

CAAXCountResult CAAXGetAttributeValueCount(AXUIElementRef element, NSAccessibilityAttributeName attribute) {
    CFIndex count = 0;
    AXError error = AXUIElementGetAttributeValueCount(element, (__bridge CFStringRef)attribute, &count);
    return (CAAXCountResult){ .error = error, .count = count };
}

AXError CAAXCopyParameterizedAttributeNames(AXUIElementRef element, void (CF_NOESCAPE ^handler)(NSArray<NSString*>* names)) {
    CFArrayRef names = NULL;
    AXError error = AXUIElementCopyParameterizedAttributeNames(element, &names);
    if (error == kAXErrorSuccess && names) { handler((__bridge NSArray<NSString*>*)names); }
    if (names) { CFRelease(names); }
    return error;
}

AXError CAAXCopyParameterizedAttributeValue(AXUIElementRef element,
                                            NSAccessibilityParameterizedAttributeName attribute,
                                            id parameter,
                                            void (CF_NOESCAPE ^handler)(id value)) {
    CFTypeRef value = NULL;
    AXError error = AXUIElementCopyParameterizedAttributeValue(element, (__bridge CFStringRef)attribute, (__bridge CFTypeRef)parameter, &value);
    if (error == kAXErrorSuccess && value) { handler((__bridge id)value); }
    if (value) { CFRelease(value); }
    return error;
}

AXError CAAXSetAttributeValue(AXUIElementRef element, NSAccessibilityAttributeName attribute, id value) {
    return AXUIElementSetAttributeValue(element, (__bridge CFStringRef)attribute, (__bridge CFTypeRef)value);
}

AXError CAAXPerformAction(AXUIElementRef element, NSAccessibilityActionName action) {
    return AXUIElementPerformAction(element, (__bridge CFStringRef)action);
}

AXError CAAXCopyElementAtPosition(AXUIElementRef element, float x, float y, void (CF_NOESCAPE ^handler)(AXUIElementRef found)) {
    AXUIElementRef found = NULL;
    AXError error = AXUIElementCopyElementAtPosition(element, x, y, &found);
    if (error == kAXErrorSuccess && found) { handler(found); }
    if (found) { CFRelease(found); }
    return error;
}

AXError CAAXSetMessagingTimeout(AXUIElementRef element, float timeoutInSeconds) {
    return AXUIElementSetMessagingTimeout(element, timeoutInSeconds);
}

// --- [VALUES]

AXValueRef _Nullable CAAXValueFromPoint(CGPoint value) { return AXValueCreate(kAXValueTypeCGPoint, &value); }
AXValueRef _Nullable CAAXValueFromSize(CGSize value) { return AXValueCreate(kAXValueTypeCGSize, &value); }
AXValueRef _Nullable CAAXValueFromRect(CGRect value) { return AXValueCreate(kAXValueTypeCGRect, &value); }
AXValueRef _Nullable CAAXValueFromRange(CFRange value) { return AXValueCreate(kAXValueTypeCFRange, &value); }

CAAXPointResult CAAXValueGetPoint(AXValueRef value) {
    CGPoint out = CGPointZero;
    bool ok = AXValueGetValue(value, kAXValueTypeCGPoint, &out);
    return (CAAXPointResult){ .ok = ok, .value = out };
}

CAAXSizeResult CAAXValueGetSize(AXValueRef value) {
    CGSize out = CGSizeZero;
    bool ok = AXValueGetValue(value, kAXValueTypeCGSize, &out);
    return (CAAXSizeResult){ .ok = ok, .value = out };
}

CAAXRectResult CAAXValueGetRect(AXValueRef value) {
    CGRect out = CGRectZero;
    bool ok = AXValueGetValue(value, kAXValueTypeCGRect, &out);
    return (CAAXRectResult){ .ok = ok, .value = out };
}

CAAXRangeResult CAAXValueGetRange(AXValueRef value) {
    CFRange out = {0, 0};
    bool ok = AXValueGetValue(value, kAXValueTypeCFRange, &out);
    return (CAAXRangeResult){ .ok = ok, .value = out };
}

CAAXErrorResult CAAXValueGetError(AXValueRef value) {
    AXError out = kAXErrorSuccess;
    bool ok = AXValueGetValue(value, kAXValueTypeAXError, &out);
    return (CAAXErrorResult){ .ok = ok, .value = out };
}

AXUIElementRef _Nullable CACastAXUIElement(id value) {
    CFTypeRef ref = (__bridge CFTypeRef)value;
    if (CFGetTypeID(ref) != AXUIElementGetTypeID()) { return NULL; }
    return (AXUIElementRef)CFRetain(ref);
}

AXValueRef _Nullable CACastAXValue(id value) {
    CFTypeRef ref = (__bridge CFTypeRef)value;
    if (CFGetTypeID(ref) != AXValueGetTypeID()) { return NULL; }
    return (AXValueRef)CFRetain(ref);
}

CGColorRef _Nullable CACastCGColor(id value) {
    CFTypeRef ref = (__bridge CFTypeRef)value;
    if (CFGetTypeID(ref) != CGColorGetTypeID()) { return NULL; }
    return (CGColorRef)CFRetain(ref);
}

AXTextMarkerRangeRef _Nullable CACastAXTextMarkerRange(id value) {
    CFTypeRef ref = (__bridge CFTypeRef)value;
    if (CFGetTypeID(ref) != AXTextMarkerRangeGetTypeID()) { return NULL; }
    return (AXTextMarkerRangeRef)CFRetain(ref);
}

AXTextMarkerRef _Nullable CACastAXTextMarker(id value) {
    CFTypeRef ref = (__bridge CFTypeRef)value;
    if (CFGetTypeID(ref) != AXTextMarkerGetTypeID()) { return NULL; }
    return (AXTextMarkerRef)CFRetain(ref);
}

NSURL* CAFilePathURL(NSURL* url) {
    CFURLRef fileURL = CFURLCreateFilePathURL(NULL, (__bridge CFURLRef)url, NULL);
    if (!fileURL) { return url; }
    return (__bridge_transfer NSURL*)fileURL;
}

// --- [INPUT_AND_DISPLAY]

OSStatus CACopySymbolicHotKeys(void (CF_NOESCAPE ^handler)(NSArray<NSDictionary<NSString*, id>*>* rows)) {
    CFArrayRef listed = NULL;
    OSStatus status = CopySymbolicHotKeys(&listed);
    if (status == noErr && listed) { handler((__bridge NSArray<NSDictionary<NSString*, id>*>*)listed); }
    if (listed) { CFRelease(listed); }
    return status;
}

void CAEnumerateStandardCursors(void (CF_NOESCAPE ^handler)(NSString* name, NSCursor* cursor)) {
    Class meta = object_getClass([NSCursor class]);
    unsigned int count = 0;
    objc_property_t* properties = class_copyPropertyList(meta, &count);
    if (!properties) { return; }
    for (unsigned int i = 0; i < count; i++) {
        const char* rawName = property_getName(properties[i]);
        if (!rawName || strcmp(rawName, "currentCursor") == 0) { continue; }
        const char* attrs = property_getAttributes(properties[i]);
        if (!attrs || strncmp(attrs, "T@\"NSCursor\"", 12) != 0) { continue; }
        SEL sel = sel_registerName(rawName);
        if (![[NSCursor class] respondsToSelector:sel]) { continue; }
        NSCursor* cursor = ((NSCursor* (*)(id, SEL))objc_msgSend)([NSCursor class], sel);
        if (cursor) { handler([NSString stringWithUTF8String:rawName], cursor); }
    }
    free(properties);
}

CGDirectDisplayID CADisplayForRect(CGRect rect) {
    CGDirectDisplayID display = kCGNullDirectDisplay;
    uint32_t count = 0;
    if (CGGetDisplaysWithRect(rect, 1, &display, &count) != kCGErrorSuccess || count == 0) { return kCGNullDirectDisplay; }
    return display;
}

CATypographicBounds CALineTypographicBounds(CTLineRef line) {
    CGFloat ascent = 0;
    CGFloat descent = 0;
    CGFloat leading = 0;
    double advance = CTLineGetTypographicBounds(line, &ascent, &descent, &leading);
    return (CATypographicBounds){ .advance = advance, .ascent = ascent, .descent = descent, .leading = leading };
}

void CAEnumerateAttributedString(NSAttributedString* string, void (CF_NOESCAPE ^handler)(NSDictionary<NSAttributedStringKey, id>* attributes, NSRange range)) {
    [string enumerateAttributesInRange:NSMakeRange(0, string.length)
                               options:0
                            usingBlock:^(NSDictionary<NSAttributedStringKey, id>* attrs, NSRange range, BOOL* stop) {
                                (void)stop;
                                handler(attrs, range);
                            }];
}
