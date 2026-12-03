#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

#include <cstdint>
#include <memory>
#include <mutex>
#include <optional>
#include <utility>

#include "CAutomation.h"
#include "cf.hpp"

// --- [CONSTANTS] -----------------------------------------------------------------------

// --- [ATTRIBUTES]

const NSAccessibilityAttributeName ca_ax_value_increment_attribute = (__bridge NSAccessibilityAttributeName)kAXValueIncrementAttribute;
const NSAccessibilityAttributeName ca_ax_selected_text_marker_range_attribute = (__bridge NSAccessibilityAttributeName)kAXSelectedTextMarkerRangeAttribute;
const NSAccessibilityAttributeName ca_ax_aria_current_attribute = (__bridge NSAccessibilityAttributeName)kAXARIACurrentAttribute;
const NSAccessibilityAttributeName ca_ax_aria_row_count_attribute = (__bridge NSAccessibilityAttributeName)kAXARIARowCountAttribute;
const NSAccessibilityAttributeName ca_ax_dom_identifier_attribute = (__bridge NSAccessibilityAttributeName)kAXDOMIdentifierAttribute;
const NSAccessibilityAttributeName ca_ax_invalid_attribute = (__bridge NSAccessibilityAttributeName)kAXInvalidAttribute;
const NSAccessibilityAttributeName ca_ax_loaded_attribute = (__bridge NSAccessibilityAttributeName)kAXLoadedAttribute;
const NSAccessibilityAttributeName ca_ax_loading_progress_attribute = (__bridge NSAccessibilityAttributeName)kAXLoadingProgressAttribute;
const NSAccessibilityAttributeName ca_ax_menu_item_cmd_char_attribute = (__bridge NSAccessibilityAttributeName)kAXMenuItemCmdCharAttribute;
const NSAccessibilityAttributeName ca_ax_menu_item_cmd_glyph_attribute = (__bridge NSAccessibilityAttributeName)kAXMenuItemCmdGlyphAttribute;
const NSAccessibilityAttributeName ca_ax_menu_item_cmd_modifiers_attribute = (__bridge NSAccessibilityAttributeName)kAXMenuItemCmdModifiersAttribute;
const NSAccessibilityAttributeName ca_ax_menu_item_cmd_virtual_key_attribute = (__bridge NSAccessibilityAttributeName)kAXMenuItemCmdVirtualKeyAttribute;
const NSAccessibilityAttributeName ca_ax_menu_item_mark_char_attribute = (__bridge NSAccessibilityAttributeName)kAXMenuItemMarkCharAttribute;
const NSAccessibilityAttributeName ca_ax_menu_item_primary_ui_element_attribute = (__bridge NSAccessibilityAttributeName)kAXMenuItemPrimaryUIElementAttribute;
const NSAccessibilityAttributeName ca_ax_value_wraps_attribute = (__bridge NSAccessibilityAttributeName)kAXValueWrapsAttribute;

// --- [ROLES]

const NSAccessibilityRole ca_ax_date_field_role = (__bridge NSAccessibilityRole)kAXDateFieldRole;
const NSAccessibilityRole ca_ax_time_field_role = (__bridge NSAccessibilityRole)kAXTimeFieldRole;

// --- [SUBROLES]

const NSAccessibilitySubrole ca_ax_application_alert_dialog_subrole = (__bridge NSAccessibilitySubrole)kAXApplicationAlertDialogSubrole;
const NSAccessibilitySubrole ca_ax_application_dialog_subrole = (__bridge NSAccessibilitySubrole)kAXApplicationDialogSubrole;

// --- [NOTIFICATIONS]

const NSAccessibilityNotificationName ca_ax_menu_opened_notification = (__bridge NSAccessibilityNotificationName)kAXMenuOpenedNotification;
const NSAccessibilityNotificationName ca_ax_menu_closed_notification = (__bridge NSAccessibilityNotificationName)kAXMenuClosedNotification;
const NSAccessibilityNotificationName ca_ax_menu_item_selected_notification = (__bridge NSAccessibilityNotificationName)kAXMenuItemSelectedNotification;
const NSAccessibilityNotificationName ca_ax_element_busy_changed_notification = (__bridge NSAccessibilityNotificationName)kAXElementBusyChangedNotification;
const NSAccessibilityNotificationName ca_ax_layout_complete_notification = (__bridge NSAccessibilityNotificationName)kAXLayoutCompleteNotification;
const NSAccessibilityNotificationName ca_ax_load_complete_notification = (__bridge NSAccessibilityNotificationName)kAXLoadCompleteNotification;

// --- [PARAMETERIZED_ATTRIBUTES]

const NSAccessibilityParameterizedAttributeName ca_ax_text_marker_range_for_ui_element_parameterized_attribute =
    (__bridge NSAccessibilityParameterizedAttributeName)kAXTextMarkerRangeForUIElementParameterizedAttribute;
const NSAccessibilityParameterizedAttributeName ca_ax_index_for_text_marker_parameterized_attribute = (__bridge NSAccessibilityParameterizedAttributeName)kAXIndexForTextMarkerParameterizedAttribute;
const NSAccessibilityParameterizedAttributeName ca_ax_text_marker_for_index_parameterized_attribute = (__bridge NSAccessibilityParameterizedAttributeName)kAXTextMarkerForIndexParameterizedAttribute;

// --- [MODELS] --------------------------------------------------------------------------

@interface CAAXNamesResult ()
- (instancetype)initWithError:(AXError)error names:(NSArray<NSString*>*)names NS_DESIGNATED_INITIALIZER;
@end

@implementation CAAXNamesResult

- (instancetype)initWithError:(AXError)error names:(NSArray<NSString*>*)names {
    self = [super init];
    if (self != nil) {
        _error = error;
        _names = [names copy];
    }
    return self;
}

@end

@interface CAAXTextResult ()
- (instancetype)initWithError:(AXError)error text:(nullable NSString*)text NS_DESIGNATED_INITIALIZER;
@end

@implementation CAAXTextResult

- (instancetype)initWithError:(AXError)error text:(nullable NSString*)text {
    self = [super init];
    if (self != nil) {
        _error = error;
        _text = [text copy];
    }
    return self;
}

@end

@interface CAAXObjectResult ()
- (instancetype)initWithError:(AXError)error value:(nullable id)value NS_DESIGNATED_INITIALIZER;
@end

@implementation CAAXObjectResult

- (instancetype)initWithError:(AXError)error value:(nullable id)value {
    self = [super init];
    if (self != nil) {
        _error = error;
        _value = value;
    }
    return self;
}

@end

@interface CAAXValuesResult ()
- (instancetype)initWithError:(AXError)error values:(NSArray<id>*)values NS_DESIGNATED_INITIALIZER;
@end

@implementation CAAXValuesResult

- (instancetype)initWithError:(AXError)error values:(NSArray<id>*)values {
    self = [super init];
    if (self != nil) {
        _error = error;
        _values = [values copy];
    }
    return self;
}

@end

@interface CAAXAttributeBatch ()
- (instancetype)initWithError:(AXError)error attributes:(NSArray<NSAccessibilityAttributeName>*)attributes values:(NSArray<id>*)values NS_DESIGNATED_INITIALIZER;
@end

@implementation CAAXAttributeBatch

- (instancetype)initWithError:(AXError)error attributes:(NSArray<NSAccessibilityAttributeName>*)attributes values:(NSArray<id>*)values {
    self = [super init];
    if (self != nil) {
        _error = error;
        _attributes = [attributes copy];
        _values = [values copy];
    }
    return self;
}

@end

@interface CAAXElementResult ()
@property (nonatomic, readonly, nullable) id boxedElement;
- (instancetype)initWithError:(AXError)error element:(ca::CfRef<AXUIElementRef>)element NS_DESIGNATED_INITIALIZER;
@end

@implementation CAAXElementResult

- (instancetype)initWithError:(AXError)error element:(ca::CfRef<AXUIElementRef>)element {
    self = [super init];
    if (self != nil) {
        _error = error;
        _boxedElement = element ? ca::bridge_release(std::move(element)) : nil;
    }
    return self;
}

- (nullable AXUIElementRef)element {
    const id _Nullable boxed = self.boxedElement;
    return boxed != nil ? (__bridge AXUIElementRef)boxed : nullptr;
}

@end

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

using ObserverHandler = void (^)(AXUIElementRef element, NSAccessibilityNotificationName notification, NSDictionary<NSString*, id>* user_info);

enum class ObserverLifecycle : std::uint8_t {
    Idle,
    Started,
    Invalidated,
};

struct ObserverRegistration {
    std::optional<AXObserverRef> observer;
    AXError status;
};

struct InvalidationResult {
    std::optional<AXObserverRef> observer;
    bool was_started;
};

// --- [SERVICES] ------------------------------------------------------------------------

class ObserverState {
public:
    ObserverState(AXError status, ca::CfRef<AXObserverRef> observer, ObserverHandler handler) noexcept
        : observer_{std::move(observer)}, handler_{[handler copy]}, status_{status} {}

    ObserverState(const ObserverState&) = delete("observer state owns its mutex and AXObserverRef");
    ObserverState(ObserverState&&) = delete("observer state owns its mutex and AXObserverRef");
    auto operator=(const ObserverState&) -> ObserverState& = delete("observer state owns its mutex and AXObserverRef");
    auto operator=(ObserverState&&) -> ObserverState& = delete("observer state owns its mutex and AXObserverRef");
    ~ObserverState() = default;

    auto status() const noexcept -> AXError { return status_; }

    __attribute__((locks_excluded(mutex_))) auto current_handler() const noexcept -> ObserverHandler _Nullable {
        const std::scoped_lock lock{mutex_};
        if (lifecycle_ == ObserverLifecycle::Invalidated) {
            return nil;
        }
        return handler_;
    }

    __attribute__((locks_excluded(mutex_))) auto for_add() const noexcept -> ObserverRegistration {
        const std::scoped_lock lock{mutex_};
        return ObserverRegistration{
            .observer = lifecycle_ != ObserverLifecycle::Invalidated && observer_ ? std::optional{observer_.get()} : std::nullopt,
            .status = status_,
        };
    }

    auto for_remove() const noexcept -> ObserverRegistration {
        return ObserverRegistration{
            .observer = observer_ ? std::optional{observer_.get()} : std::nullopt,
            .status = status_,
        };
    }

    __attribute__((locks_excluded(mutex_))) auto begin_start(CAAXObserver* owner) noexcept -> std::optional<AXObserverRef> {
        const std::scoped_lock lock{mutex_};
        if (lifecycle_ != ObserverLifecycle::Idle || !observer_) {
            return std::nullopt;
        }
        lifecycle_ = ObserverLifecycle::Started;
        run_loop_retain_ = owner;
        return observer_.get();
    }

    __attribute__((locks_excluded(mutex_))) auto is_started() const noexcept -> bool {
        const std::scoped_lock lock{mutex_};
        return lifecycle_ == ObserverLifecycle::Started;
    }

    __attribute__((locks_excluded(mutex_))) auto begin_invalidate() noexcept -> InvalidationResult {
        ObserverHandler _Nullable released = nil;
        const auto result = [&] __attribute__((locks_excluded(mutex_))) noexcept -> InvalidationResult {
            const std::scoped_lock lock{mutex_};
            if (lifecycle_ == ObserverLifecycle::Invalidated) {
                return InvalidationResult{.observer = std::nullopt, .was_started = false};
            }
            const bool started = lifecycle_ == ObserverLifecycle::Started;
            lifecycle_ = ObserverLifecycle::Invalidated;
            released = std::exchange(handler_, nil);
            return InvalidationResult{
                .observer = observer_ ? std::optional{observer_.get()} : std::nullopt,
                .was_started = started,
            };
        }();
        if (released != nil) {
            released = nil;
        }
        return result;
    }

    __attribute__((locks_excluded(mutex_))) auto release_run_loop_retain() noexcept -> void {
        CAAXObserver* _Nullable released = nil;
        {
            const std::scoped_lock lock{mutex_};
            released = std::exchange(run_loop_retain_, nil);
        }
        if (released != nil) {
            released = nil;
        }
    }

private:
    ca::CfRef<AXObserverRef> observer_;
    mutable std::mutex mutex_;
    ObserverHandler _Nullable handler_ __attribute__((guarded_by(mutex_)));
    CAAXObserver* _Nullable run_loop_retain_ __attribute__((guarded_by(mutex_))) = nil;
    AXError status_;
    ObserverLifecycle lifecycle_ __attribute__((guarded_by(mutex_))) = ObserverLifecycle::Idle;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto run_on_main_run_loop(dispatch_block_t block) noexcept -> void {
    if ([NSThread isMainThread]) {
        block();
    } else {
        dispatch_async(dispatch_get_main_queue(), block);
    }
}

template <AXValueType Type, typename Value>
auto make_ax_value(const Value& value) noexcept -> ca::CfRef<AXValueRef> {
    return ca::CfRef<AXValueRef>{AXValueCreate(Type, &value)};
}

auto filter_attributes(NSArray<NSAccessibilityAttributeName>* names, NSArray<NSAccessibilityAttributeName>* excluded) noexcept -> NSArray<NSAccessibilityAttributeName>* {
    if (excluded.count == 0U) {
        return names;
    }
    NSSet<NSAccessibilityAttributeName>* const skipped = [NSSet setWithArray:excluded];
    NSMutableArray<NSAccessibilityAttributeName>* const kept = [NSMutableArray arrayWithCapacity:names.count];
    for (NSAccessibilityAttributeName name in names) {
        if (![skipped containsObject:name]) {
            [kept addObject:name];
        }
    }
    return kept;
}

auto make_names_result(AXError error, ca::CfRef<CFArrayRef> names) noexcept -> CAAXNamesResult* {
    NSArray<NSString*>* const bridged = error == kAXErrorSuccess && names ? static_cast<NSArray<NSString*>*>(ca::bridge_release(std::move(names))) : @[];
    return [[CAAXNamesResult alloc] initWithError:error names:bridged];
}

auto make_values_result(AXError error, ca::CfRef<CFArrayRef> values) noexcept -> CAAXValuesResult* {
    NSArray<id>* const bridged = error == kAXErrorSuccess && values ? static_cast<NSArray<id>*>(ca::bridge_release(std::move(values))) : @[];
    return [[CAAXValuesResult alloc] initWithError:error values:bridged];
}

auto make_object_result(AXError error, ca::CfRef<CFTypeRef> value) noexcept -> CAAXObjectResult* {
    const id _Nullable bridged = error == kAXErrorSuccess && value ? ca::bridge_release(std::move(value)) : nil;
    return [[CAAXObjectResult alloc] initWithError:error value:bridged];
}

}

// --- [SERVICES] ------------------------------------------------------------------------

@interface CAAXObserver ()
@property (nonatomic, readonly) std::shared_ptr<ObserverState> state;
@end

@implementation CAAXObserver

- (instancetype)initWithPID:(pid_t)pid handler:(ObserverHandler)handler {
    self = [super init];
    if (self == nil) {
        return nil;
    }
    const AXObserverCallbackWithInfo callback = [](AXObserverRef, AXUIElementRef element, CFStringRef notification, CFDictionaryRef _Nullable info, void* _Nullable refcon) noexcept {
        if (refcon == nullptr) {
            return;
        }
        @autoreleasepool {
            const auto* const state = static_cast<const ObserverState*>(refcon);
            const ObserverHandler _Nullable active = state->current_handler();
            if (active == nil) {
                return;
            }
            NSDictionary<NSString*, id>* const user_info = info != nullptr ? (__bridge NSDictionary<NSString*, id>*)info : @{};
            active(element, (__bridge NSAccessibilityNotificationName)notification, user_info);
        }
    };
    ca::CfRef<AXObserverRef> created;
    const AXError status = AXObserverCreateWithInfoCallback(pid, callback, std::out_ptr(created));
    _state = std::make_shared<ObserverState>(status, status == kAXErrorSuccess ? std::move(created) : ca::CfRef<AXObserverRef>{}, handler);
    return self;
}

- (AXError)status {
    return self.state->status();
}

- (AXError)addNotification:(NSAccessibilityNotificationName)notification forElement:(AXUIElementRef)element {
    const std::shared_ptr<ObserverState> state = self.state;
    const ObserverRegistration registration = state->for_add();
    if (!registration.observer) {
        return registration.status == kAXErrorSuccess ? kAXErrorInvalidUIElementObserver : registration.status;
    }
    return AXObserverAddNotification(*registration.observer, element, (__bridge CFStringRef)notification, state.get());
}

- (AXError)removeNotification:(NSAccessibilityNotificationName)notification forElement:(AXUIElementRef)element {
    const ObserverRegistration registration = self.state->for_remove();
    if (!registration.observer) {
        return registration.status == kAXErrorSuccess ? kAXErrorInvalidUIElementObserver : registration.status;
    }
    return AXObserverRemoveNotification(*registration.observer, element, (__bridge CFStringRef)notification);
}

- (void)startOnMainRunLoop {
    const std::shared_ptr<ObserverState> state = self.state;
    const auto observer = state->begin_start(self);
    if (!observer) {
        return;
    }
    auto* const source = AXObserverGetRunLoopSource(*observer);
    run_on_main_run_loop(^{
        if (state->is_started()) {
            CFRunLoopAddSource(CFRunLoopGetMain(), source, kCFRunLoopCommonModes);
        }
    });
}

- (void)invalidate {
    const std::shared_ptr<ObserverState> state = self.state;
    const InvalidationResult invalidation = state->begin_invalidate();
    if (!invalidation.was_started || !invalidation.observer) {
        return;
    }
    auto* const source = AXObserverGetRunLoopSource(*invalidation.observer);
    run_on_main_run_loop(^{
        CFRunLoopRemoveSource(CFRunLoopGetMain(), source, kCFRunLoopCommonModes);
        state->release_run_loop_retain();
    });
}

@end

// --- [COMPOSITION] ---------------------------------------------------------------------

// --- [ACCESSIBILITY]

extern "C" CAAXPIDResult ca_ax_pid(AXUIElementRef element) noexcept {
    pid_t pid = 0;
    const AXError error = AXUIElementGetPid(element, &pid);
    return CAAXPIDResult{.error = error, .pid = pid};
}

extern "C" CAAXBoolResult ca_ax_is_attribute_settable(AXUIElementRef element, NSAccessibilityAttributeName attribute) noexcept {
    Boolean settable = 0U;
    const AXError error = AXUIElementIsAttributeSettable(element, (__bridge CFStringRef)attribute, &settable);
    return CAAXBoolResult{.error = error, .value = settable != 0U ? static_cast<std::uint8_t>(1U) : static_cast<std::uint8_t>(0U)};
}

extern "C" CAAXCountResult ca_ax_attribute_value_count(AXUIElementRef element, NSAccessibilityAttributeName attribute) noexcept {
    CFIndex count = 0;
    const AXError error = AXUIElementGetAttributeValueCount(element, (__bridge CFStringRef)attribute, &count);
    return CAAXCountResult{.count = static_cast<std::int64_t>(count), .error = error};
}

extern "C" CAAXAttributeBatch* ca_ax_copy_all_attributes(AXUIElementRef element, NSArray<NSAccessibilityAttributeName>* excluded) noexcept {
    @autoreleasepool {
        ca::CfRef<CFArrayRef> listed;
        const AXError listed_error = AXUIElementCopyAttributeNames(element, std::out_ptr(listed));
        if (listed_error != kAXErrorSuccess || !listed) {
            return [[CAAXAttributeBatch alloc] initWithError:listed_error attributes:@[] values:@[]];
        }
        auto* const raw_names = static_cast<NSArray<NSAccessibilityAttributeName>*>(ca::bridge_release(std::move(listed)));
        NSArray<NSAccessibilityAttributeName>* const requested = filter_attributes(raw_names, excluded);
        ca::CfRef<CFArrayRef> copied;
        const AXError values_error = AXUIElementCopyMultipleAttributeValues(element, (__bridge CFArrayRef)requested, 0U, std::out_ptr(copied));
        NSArray<id>* const values = values_error == kAXErrorSuccess && copied ? static_cast<NSArray<id>*>(ca::bridge_release(std::move(copied))) : @[];
        return [[CAAXAttributeBatch alloc] initWithError:values_error attributes:requested values:values];
    }
}

extern "C" CAAXValuesResult* ca_ax_copy_multiple_attribute_values(AXUIElementRef element, NSArray<NSAccessibilityAttributeName>* attributes, AXCopyMultipleAttributeOptions options) noexcept {
    @autoreleasepool {
        ca::CfRef<CFArrayRef> values;
        const AXError error = AXUIElementCopyMultipleAttributeValues(element, (__bridge CFArrayRef)attributes, options, std::out_ptr(values));
        return make_values_result(error, std::move(values));
    }
}

extern "C" CAAXObjectResult* ca_ax_copy_attribute_value(AXUIElementRef element, NSAccessibilityAttributeName attribute) noexcept {
    @autoreleasepool {
        ca::CfRef<CFTypeRef> value;
        const AXError error = AXUIElementCopyAttributeValue(element, (__bridge CFStringRef)attribute, std::out_ptr(value));
        return make_object_result(error, std::move(value));
    }
}

extern "C" CAAXValuesResult* ca_ax_copy_attribute_values(AXUIElementRef element, NSAccessibilityAttributeName attribute, int64_t index, int64_t max_values) noexcept {
    @autoreleasepool {
        if (index < 0 || max_values < 0) {
            return [[CAAXValuesResult alloc] initWithError:kAXErrorIllegalArgument values:@[]];
        }
        ca::CfRef<CFArrayRef> values;
        const AXError error = AXUIElementCopyAttributeValues(element, (__bridge CFStringRef)attribute, static_cast<CFIndex>(index), static_cast<CFIndex>(max_values), std::out_ptr(values));
        return make_values_result(error, std::move(values));
    }
}

extern "C" CAAXNamesResult* ca_ax_copy_action_names(AXUIElementRef element) noexcept {
    @autoreleasepool {
        ca::CfRef<CFArrayRef> names;
        const AXError error = AXUIElementCopyActionNames(element, std::out_ptr(names));
        return make_names_result(error, std::move(names));
    }
}

extern "C" CAAXTextResult* ca_ax_copy_action_description(AXUIElementRef element, NSAccessibilityActionName action) noexcept {
    @autoreleasepool {
        ca::CfRef<CFStringRef> text;
        const AXError error = AXUIElementCopyActionDescription(element, (__bridge CFStringRef)action, std::out_ptr(text));
        NSString* const _Nullable bridged = error == kAXErrorSuccess && text ? static_cast<NSString*>(ca::bridge_release(std::move(text))) : nil;
        return [[CAAXTextResult alloc] initWithError:error text:bridged];
    }
}

extern "C" CAAXNamesResult* ca_ax_copy_parameterized_attribute_names(AXUIElementRef element) noexcept {
    @autoreleasepool {
        ca::CfRef<CFArrayRef> names;
        const AXError error = AXUIElementCopyParameterizedAttributeNames(element, std::out_ptr(names));
        return make_names_result(error, std::move(names));
    }
}

extern "C" CAAXObjectResult* ca_ax_copy_parameterized_attribute_value(AXUIElementRef element, NSAccessibilityParameterizedAttributeName attribute, id parameter) noexcept {
    @autoreleasepool {
        ca::CfRef<CFTypeRef> value;
        const AXError error = AXUIElementCopyParameterizedAttributeValue(element, (__bridge CFStringRef)attribute, (__bridge CFTypeRef)parameter, std::out_ptr(value));
        return make_object_result(error, std::move(value));
    }
}

extern "C" CAAXElementResult* ca_ax_copy_element_at_position(AXUIElementRef element, float pos_x, float pos_y) noexcept {
    @autoreleasepool {
        ca::CfRef<AXUIElementRef> found;
        const AXError error = AXUIElementCopyElementAtPosition(element, pos_x, pos_y, std::out_ptr(found));
        return [[CAAXElementResult alloc] initWithError:error element:error == kAXErrorSuccess ? std::move(found) : ca::CfRef<AXUIElementRef>{}];
    }
}

// --- [VALUES]

extern "C" AXValueRef _Nullable ca_ax_value_from_point(CGPoint value) noexcept { return make_ax_value<kAXValueTypeCGPoint>(value).release(); }

extern "C" AXValueRef _Nullable ca_ax_value_from_size(CGSize value) noexcept { return make_ax_value<kAXValueTypeCGSize>(value).release(); }

extern "C" AXValueRef _Nullable ca_ax_value_from_rect(CGRect value) noexcept { return make_ax_value<kAXValueTypeCGRect>(value).release(); }

extern "C" AXValueRef _Nullable ca_ax_value_from_range(CFRange value) noexcept { return make_ax_value<kAXValueTypeCFRange>(value).release(); }

extern "C" CAAXDecodedValue ca_ax_decode_value(AXValueRef value) noexcept {
    CAAXDecodedValue decoded{
        .rect = CGRectZero,
        .point = CGPointZero,
        .size = CGSizeZero,
        .range = CFRange{.location = 0, .length = 0},
        .type = kAXValueTypeIllegal,
        .error = kAXErrorSuccess,
    };
    switch (AXValueGetType(value)) {
    case kAXValueTypeCGPoint:
        if (AXValueGetValue(value, kAXValueTypeCGPoint, &decoded.point) != 0U) {
            decoded.type = kAXValueTypeCGPoint;
        }
        return decoded;
    case kAXValueTypeCGSize:
        if (AXValueGetValue(value, kAXValueTypeCGSize, &decoded.size) != 0U) {
            decoded.type = kAXValueTypeCGSize;
        }
        return decoded;
    case kAXValueTypeCGRect:
        if (AXValueGetValue(value, kAXValueTypeCGRect, &decoded.rect) != 0U) {
            decoded.type = kAXValueTypeCGRect;
        }
        return decoded;
    case kAXValueTypeCFRange:
        if (AXValueGetValue(value, kAXValueTypeCFRange, &decoded.range) != 0U) {
            decoded.type = kAXValueTypeCFRange;
        }
        return decoded;
    case kAXValueTypeAXError:
        if (AXValueGetValue(value, kAXValueTypeAXError, &decoded.error) != 0U) {
            decoded.type = kAXValueTypeAXError;
        }
        return decoded;
    case kAXValueTypeIllegal:
        return decoded;
    }
    return decoded;
}

extern "C" AXUIElementRef _Nullable ca_cast_ax_ui_element(id value) noexcept { return ca::cast_cf<AXUIElementRef, AXUIElementGetTypeID>(value); }

extern "C" AXValueRef _Nullable ca_cast_ax_value(id value) noexcept { return ca::cast_cf<AXValueRef, AXValueGetTypeID>(value); }

extern "C" CGColorRef _Nullable ca_cast_cg_color(id value) noexcept { return ca::cast_cf<CGColorRef, CGColorGetTypeID>(value); }

extern "C" AXTextMarkerRangeRef _Nullable ca_cast_ax_text_marker_range(id value) noexcept { return ca::cast_cf<AXTextMarkerRangeRef, AXTextMarkerRangeGetTypeID>(value); }

extern "C" AXTextMarkerRef _Nullable ca_cast_ax_text_marker(id value) noexcept { return ca::cast_cf<AXTextMarkerRef, AXTextMarkerGetTypeID>(value); }
