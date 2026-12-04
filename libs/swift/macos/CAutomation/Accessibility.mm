#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

#include <algorithm>
#include <array>
#include <cstdint>
#include <expected>
#include <initializer_list>
#include <memory>
#include <mutex>
#include <optional>
#include <ranges>
#include <tuple>
#include <utility>

#include "CAutomation.h"
#include "cf.hpp"

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

using ObserverHandler = void (^)(AXUIElementRef element, NSAccessibilityNotificationName notification, NSDictionary<NSString*, id>* user_info);
using AttributeVisitor = void (^)(NSAccessibilityAttributeName name, id value);
using ActionVisitor = void (^)(NSAccessibilityActionName action, NSString* _Nullable description);
using DescriptionFilter = bool (^)(NSAccessibilityActionName action);

enum class ObserverLifecycle : std::uint8_t {
    Idle,
    Started,
    Invalidated,
};

enum class RoleFact : std::uint8_t {
    None,
    Settable,
    Rows,
    Window,
};

}

// --- [CONSTANTS] -----------------------------------------------------------------------

const NSAccessibilityAttributeName ca_ax_manual_accessibility_attribute = (__bridge NSAccessibilityAttributeName)kAXManualAccessibilityAttribute;
const NSAccessibilityParameterizedAttributeName ca_ax_select_text_with_criteria_parameterized_attribute =
    (__bridge NSAccessibilityParameterizedAttributeName)kAXSelectTextWithCriteriaParameterizedAttribute;
const CGEventType ca_appkit_defined_event_type = static_cast<CGEventType>(NX_KITDEFINED);
const AXMenuItemModifiers ca_function_modifier = static_cast<AXMenuItemModifiers>(1U << 4U);

static_assert(sizeof(CAAXDecodedValue) == 88U);
static_assert(sizeof(CAAXElementMeta) == 24U);
static_assert(sizeof(CAAXFrameResult) == 40U);

// --- [MODELS] --------------------------------------------------------------------------

namespace {

struct ObserverRegistration {
    std::optional<AXObserverRef> observer;
    AXError status;
};

struct InvalidationResult {
    std::optional<AXObserverRef> attached;
    ObserverHandler _Nullable handler;
    CAAXObserver* _Nullable owner;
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
        const std::scoped_lock lock{mutex_};
        const bool started = lifecycle_ == ObserverLifecycle::Started;
        lifecycle_ = ObserverLifecycle::Invalidated;
        return InvalidationResult{
            .attached = started && observer_ ? std::optional{observer_.get()} : std::nullopt,
            .handler = std::exchange(handler_, nil),
            .owner = std::exchange(run_loop_retain_, nil),
        };
    }

private:
    ca::CfRef<AXObserverRef> observer_;
    mutable std::mutex mutex_;
    ObserverHandler _Nullable handler_ __attribute__((guarded_by(mutex_)));
    CAAXObserver* _Nullable run_loop_retain_ __attribute__((guarded_by(mutex_))) = nil;
    AXError status_;
    ObserverLifecycle lifecycle_ __attribute__((guarded_by(mutex_))) = ObserverLifecycle::Idle;
};

}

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
    const std::shared_ptr<ObserverState> state = self.state;
    const ObserverRegistration registration = state->for_remove();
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
    ca::run_on_main_async(^{
        if (state->is_started()) {
            CFRunLoopAddSource(CFRunLoopGetMain(), source, kCFRunLoopCommonModes);
        }
    });
}

- (void)invalidate {
    const InvalidationResult invalidation = self.state->begin_invalidate();
    if (!invalidation.attached) {
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(*invalidation.attached), kCFRunLoopCommonModes);
    });
}

@end

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

template <typename Pointee>
auto bridge_release(std::unique_ptr<Pointee, ca::CfDeleter> ref) noexcept -> id {
    return CFBridgingRelease(ref.release());
}

template <typename Ref, CFTypeID (*TypeID)()>
auto cast_cf(id value) noexcept -> Ref _Nullable {
    const auto ref = (__bridge CFTypeRef)value;
    return CFGetTypeID(ref) == TypeID() ? (__bridge_retained Ref)value : nullptr;
}

template <auto Copy>
auto copy_names(AXUIElementRef element, void(CF_NOESCAPE ^ handler)(NSArray<NSString*>* names)) noexcept -> AXError {
    @autoreleasepool {
        ca::CfRef<CFArrayRef> names;
        const AXError error = Copy(element, std::out_ptr(names));
        if (error == kAXErrorSuccess && names) {
            handler(static_cast<NSArray<NSString*>*>(bridge_release(std::move(names))));
        }
        return error;
    }
}

template <AXValueType Type, typename Value>
auto make_ax_value(const Value& value) noexcept -> ca::CfRef<AXValueRef> {
    return ca::CfRef<AXValueRef>{AXValueCreate(Type, &value)};
}

auto cf_string_in(CFStringRef _Nullable value, std::initializer_list<CFStringRef> matches) noexcept -> bool {
    return value != nullptr && std::ranges::any_of(matches, [value](CFStringRef candidate) noexcept { return CFEqual(value, candidate) != 0U; });
}

auto is_absent_ax_error(CFTypeRef value) noexcept -> bool {
    if (CFGetTypeID(value) != AXValueGetTypeID()) {
        return false;
    }
    const auto boxed = static_cast<AXValueRef>(value);
    if (AXValueGetType(boxed) != kAXValueTypeAXError) {
        return false;
    }
    AXError err = kAXErrorSuccess;
    return AXValueGetValue(boxed, kAXValueTypeAXError, &err) != 0U && (err == kAXErrorNoValue || err == kAXErrorAttributeUnsupported);
}

auto is_answered(AXError error) noexcept -> bool { return error == kAXErrorSuccess || error == kAXErrorFailure || error == kAXErrorAttributeUnsupported || error == kAXErrorActionUnsupported; }

auto read_attributes(AXUIElementRef element, AttributeVisitor on_attribute) noexcept -> std::expected<RoleFact, AXError> {
    ca::CfRef<CFArrayRef> listed;
    const AXError listed_error = AXUIElementCopyAttributeNames(element, std::out_ptr(listed));
    if (listed_error != kAXErrorSuccess || !listed) {
        return std::unexpected{listed_error};
    }
    NSMutableArray<NSAccessibilityAttributeName>* const names = [(__bridge NSArray<NSAccessibilityAttributeName>*)listed.get() mutableCopy];
    [names removeObject:NSAccessibilityRowsAttribute];
    ca::CfRef<CFArrayRef> values;
    const AXError error = AXUIElementCopyMultipleAttributeValues(element, (__bridge CFArrayRef)names, 0U, std::out_ptr(values));
    if (error != kAXErrorSuccess || !values) {
        return std::unexpected{error};
    }
    const auto attributes = std::views::zip(ca::elements<CFStringRef>((__bridge CFArrayRef)names), ca::elements(values.get()));
    for (const auto [name, value] : attributes | std::views::filter([](const auto& attribute) noexcept { return !is_absent_ax_error(std::get<1>(attribute)); })) {
        on_attribute((__bridge NSAccessibilityAttributeName)name, (__bridge id)value);
    }
    const auto role = std::ranges::find_if(attributes, [](const auto& attribute) noexcept {
        const auto [name, value] = attribute;
        return CFEqual(name, kAXRoleAttribute) != 0U && CFGetTypeID(value) == CFStringGetTypeID();
    });
    const CFStringRef _Nullable kind = role == attributes.end() ? nullptr : static_cast<CFStringRef>(std::get<1>(*role));
    return cf_string_in(kind, {kAXTextFieldRole, kAXTextAreaRole})                                        ? RoleFact::Settable
           : cf_string_in(kind, {kAXTableRole, kAXOutlineRole, kAXListRole, kAXBrowserRole, kAXGridRole}) ? RoleFact::Rows
           : cf_string_in(kind, {kAXWindowRole, kAXSheetRole, kAXDrawerRole, kAXPopoverRole})             ? RoleFact::Window
                                                                                                          : RoleFact::None;
}

auto read_actions(AXUIElementRef element, ActionVisitor on_action, DescriptionFilter needs_description) noexcept -> std::expected<void, AXError> {
    ca::CfRef<CFArrayRef> actions;
    const AXError listed = AXUIElementCopyActionNames(element, std::out_ptr(actions));
    if (!is_answered(listed)) {
        return std::unexpected{listed};
    }
    const AXError described = listed == kAXErrorSuccess && actions
                                  ? std::ranges::fold_left(ca::elements<CFStringRef>(actions.get()),
                                                           kAXErrorSuccess,
                                                           [&](AXError state, CFStringRef action) noexcept -> AXError {
                                                               const auto name = (__bridge NSAccessibilityActionName)action;
                                                               ca::CfRef<CFStringRef> description;
                                                               const AXError error = state == kAXErrorSuccess && needs_description(name)
                                                                                         ? AXUIElementCopyActionDescription(element, action, std::out_ptr(description))
                                                                                         : state;
                                                               on_action(name, error == kAXErrorSuccess && description ? static_cast<NSString*>(bridge_release(std::move(description))) : nil);
                                                               return error == kAXErrorCannotComplete ? error : state;
                                                           })
                                  : kAXErrorSuccess;
    return described == kAXErrorSuccess ? std::expected<void, AXError>{} : std::unexpected{described};
}

auto read_role_fact(AXUIElementRef element, RoleFact fact) noexcept -> CAAXElementMeta {
    const auto reported = [](AXError error) noexcept { return error == kAXErrorCannotComplete ? error : kAXErrorSuccess; };
    switch (fact) {
    case RoleFact::None:
        return CAAXElementMeta{.row_count = 0, .window = kCGNullWindowID, .error = kAXErrorSuccess, .settable = -1, .flags = 0U};
    case RoleFact::Settable: {
        Boolean writable = 0U;
        const AXError error = AXUIElementIsAttributeSettable(element, kAXValueAttribute, &writable);
        return CAAXElementMeta{.row_count = 0, .window = kCGNullWindowID, .error = reported(error), .settable = error != kAXErrorSuccess ? -1 : writable != 0U ? 1 : 0, .flags = 0U};
    }
    case RoleFact::Rows: {
        CFIndex rows = 0;
        const AXError error = AXUIElementGetAttributeValueCount(element, kAXRowsAttribute, &rows);
        const bool counted = error == kAXErrorSuccess;
        return CAAXElementMeta{.row_count = counted ? rows : 0, .window = kCGNullWindowID, .error = reported(error), .settable = -1, .flags = counted ? CAAXElementMetaFlagsHasRowCount : 0U};
    }
    case RoleFact::Window: {
        CGWindowID window = kCGNullWindowID;
        const bool found = _AXUIElementGetWindow(element, &window) == kAXErrorSuccess;
        return CAAXElementMeta{.row_count = 0, .window = found ? window : kCGNullWindowID, .error = kAXErrorSuccess, .settable = -1, .flags = found ? CAAXElementMetaFlagsHasWindow : 0U};
    }
    }
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

// --- [ACCESSIBILITY]

extern "C" CAAXPIDResult ca_ax_pid(AXUIElementRef element) noexcept {
    pid_t pid = 0;
    const AXError error = AXUIElementGetPid(element, &pid);
    return CAAXPIDResult{.error = error, .pid = pid};
}

extern "C" CAAXPIDResult ca_ax_actual_pid(AXUIElementRef element) noexcept {
    pid_t pid = 0;
    const AXError error = _AXUIElementGetActualPid(element, &pid);
    return CAAXPIDResult{.error = error, .pid = pid};
}

extern "C" CAAXWindowResult ca_ax_window_number(AXUIElementRef element) noexcept {
    CGWindowID window = kCGNullWindowID;
    const AXError error = _AXUIElementGetWindow(element, &window);
    return CAAXWindowResult{.error = error, .window = window};
}

extern "C" CAAXFrameResult ca_ax_read_frame(AXUIElementRef element) noexcept {
    CAAXFrameResult result{.frame = CGRectZero, .error = kAXErrorSuccess, .has_frame = 0U};
    std::array<const void*, 2> attrs{kAXPositionAttribute, kAXSizeAttribute};
    const ca::CfRef<CFArrayRef> requested{CFArrayCreate(kCFAllocatorDefault, attrs.data(), static_cast<CFIndex>(attrs.size()), &kCFTypeArrayCallBacks)};
    ca::CfRef<CFArrayRef> values;
    result.error = AXUIElementCopyMultipleAttributeValues(element, requested.get(), 0U, std::out_ptr(values));
    if (result.error == kAXErrorSuccess && values && CFArrayGetCount(values.get()) == 2) {
        const CFTypeRef raw_pos = CFArrayGetValueAtIndex(values.get(), 0);
        const CFTypeRef raw_size = CFArrayGetValueAtIndex(values.get(), 1);
        CGPoint origin = CGPointZero;
        CGSize size = CGSizeZero;
        if (raw_pos != nullptr && raw_size != nullptr && CFGetTypeID(raw_pos) == AXValueGetTypeID() && CFGetTypeID(raw_size) == AXValueGetTypeID()
            && AXValueGetValue(static_cast<AXValueRef>(raw_pos), kAXValueTypeCGPoint, &origin) != 0U && AXValueGetValue(static_cast<AXValueRef>(raw_size), kAXValueTypeCGSize, &size) != 0U) {
            result.frame = CGRect{.origin = origin, .size = size};
            result.has_frame = 1U;
        }
    }
    return result;
}

extern "C" CAAXBoolResult ca_ax_is_attribute_settable(AXUIElementRef element, NSAccessibilityAttributeName attribute) noexcept {
    Boolean settable = 0U;
    const AXError error = AXUIElementIsAttributeSettable(element, (__bridge CFStringRef)attribute, &settable);
    return CAAXBoolResult{.error = error, .value = settable != 0U ? 1U : 0U};
}

extern "C" CAAXCountResult ca_ax_attribute_value_count(AXUIElementRef element, NSAccessibilityAttributeName attribute) noexcept {
    CFIndex count = 0;
    const AXError error = AXUIElementGetAttributeValueCount(element, (__bridge CFStringRef)attribute, &count);
    return CAAXCountResult{.count = static_cast<std::int64_t>(count), .error = error, .reserved = 0U};
}

extern "C" CAAXElementMeta ca_ax_read_element(AXUIElementRef element,
                                              void(CF_NOESCAPE ^ on_attribute)(NSAccessibilityAttributeName name, id value),
                                              void(CF_NOESCAPE ^ on_action)(NSAccessibilityActionName action, NSString* _Nullable description),
                                              bool(CF_NOESCAPE ^ needs_description)(NSAccessibilityActionName action)) noexcept {
    @autoreleasepool {
        const auto fact =
            read_attributes(element, on_attribute).and_then([&](RoleFact read) { return read_actions(element, on_action, needs_description).transform([read] noexcept { return read; }); });
        return fact ? read_role_fact(element, *fact) : CAAXElementMeta{.row_count = 0, .window = kCGNullWindowID, .error = fact.error(), .settable = -1, .flags = 0U};
    }
}

extern "C" AXError ca_ax_copy_attribute_value(AXUIElementRef element, NSAccessibilityAttributeName attribute, void(CF_NOESCAPE ^ handler)(id value)) noexcept {
    @autoreleasepool {
        ca::CfRef<CFTypeRef> value;
        const AXError error = AXUIElementCopyAttributeValue(element, (__bridge CFStringRef)attribute, std::out_ptr(value));
        if (error == kAXErrorSuccess && value) {
            handler(bridge_release(std::move(value)));
        }
        return error;
    }
}

extern "C" AXError ca_ax_copy_multiple_attribute_values(AXUIElementRef element,
                                                        NSArray<NSAccessibilityAttributeName>* attributes,
                                                        AXCopyMultipleAttributeOptions options,
                                                        void(CF_NOESCAPE ^ handler)(NSArray<id>* values)) noexcept {
    @autoreleasepool {
        ca::CfRef<CFArrayRef> values;
        const AXError error = AXUIElementCopyMultipleAttributeValues(element, (__bridge CFArrayRef)attributes, options, std::out_ptr(values));
        if (error == kAXErrorSuccess && values) {
            handler(static_cast<NSArray<id>*>(bridge_release(std::move(values))));
        }
        return error;
    }
}

extern "C" AXError
ca_ax_copy_attribute_values(AXUIElementRef element, NSAccessibilityAttributeName attribute, int64_t index, int64_t max_values, void(CF_NOESCAPE ^ handler)(NSArray<id>* values)) noexcept {
    @autoreleasepool {
        if (index < 0 || max_values < 0) {
            return kAXErrorIllegalArgument;
        }
        ca::CfRef<CFArrayRef> values;
        const AXError error = AXUIElementCopyAttributeValues(element, (__bridge CFStringRef)attribute, static_cast<CFIndex>(index), static_cast<CFIndex>(max_values), std::out_ptr(values));
        if (error == kAXErrorSuccess && values) {
            handler(static_cast<NSArray<id>*>(bridge_release(std::move(values))));
        }
        return error;
    }
}

extern "C" AXError ca_ax_copy_action_names(AXUIElementRef element, void(CF_NOESCAPE ^ handler)(NSArray<NSString*>* names)) noexcept { return copy_names<AXUIElementCopyActionNames>(element, handler); }

extern "C" AXError ca_ax_copy_parameterized_attribute_names(AXUIElementRef element, void(CF_NOESCAPE ^ handler)(NSArray<NSString*>* names)) noexcept {
    return copy_names<AXUIElementCopyParameterizedAttributeNames>(element, handler);
}

extern "C" AXError ca_ax_copy_parameterized_attribute_value(AXUIElementRef element, NSAccessibilityParameterizedAttributeName attribute, id parameter, void(CF_NOESCAPE ^ handler)(id value)) noexcept {
    @autoreleasepool {
        ca::CfRef<CFTypeRef> value;
        const AXError error = AXUIElementCopyParameterizedAttributeValue(element, (__bridge CFStringRef)attribute, (__bridge CFTypeRef)parameter, std::out_ptr(value));
        if (error == kAXErrorSuccess && value) {
            handler(bridge_release(std::move(value)));
        }
        return error;
    }
}

extern "C" AXError ca_ax_copy_element_at_position(AXUIElementRef element, float pos_x, float pos_y, void(CF_NOESCAPE ^ handler)(AXUIElementRef found)) noexcept {
    @autoreleasepool {
        ca::CfRef<AXUIElementRef> found;
        const AXError error = AXUIElementCopyElementAtPosition(element, pos_x, pos_y, std::out_ptr(found));
        if (error == kAXErrorSuccess && found) {
            handler(found.get());
        }
        return error;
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
        .range = CFRangeMake(0, 0),
        .error = kAXErrorSuccess,
        .type = kAXValueTypeIllegal,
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

extern "C" AXUIElementRef _Nullable ca_cast_ax_ui_element(id value) noexcept { return cast_cf<AXUIElementRef, AXUIElementGetTypeID>(value); }

extern "C" AXValueRef _Nullable ca_cast_ax_value(id value) noexcept { return cast_cf<AXValueRef, AXValueGetTypeID>(value); }

extern "C" CGColorRef _Nullable ca_cast_cg_color(id value) noexcept { return cast_cf<CGColorRef, CGColorGetTypeID>(value); }

extern "C" AXTextMarkerRangeRef _Nullable ca_cast_ax_text_marker_range(id value) noexcept { return cast_cf<AXTextMarkerRangeRef, AXTextMarkerRangeGetTypeID>(value); }

extern "C" AXTextMarkerRef _Nullable ca_cast_ax_text_marker(id value) noexcept { return cast_cf<AXTextMarkerRef, AXTextMarkerGetTypeID>(value); }
