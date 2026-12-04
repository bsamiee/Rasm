#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

#include <algorithm>
#include <array>
#include <cstdint>
#include <initializer_list>
#include <memory>
#include <mutex>
#include <optional>
#include <utility>

#include "CAutomation.h"
#include "cf.hpp"

// --- [CONSTANTS] -----------------------------------------------------------------------

const NSAccessibilityAttributeName ca_ax_manual_accessibility_attribute = (__bridge NSAccessibilityAttributeName)kAXManualAccessibilityAttribute;
const NSAccessibilityParameterizedAttributeName ca_ax_select_text_with_criteria_parameterized_attribute =
    (__bridge NSAccessibilityParameterizedAttributeName)kAXSelectTextWithCriteriaParameterizedAttribute;
const CGEventType ca_appkit_defined_event_type = static_cast<CGEventType>(NX_KITDEFINED);
const AXMenuItemModifiers ca_function_modifier = static_cast<AXMenuItemModifiers>(1U << 4U);

static_assert(sizeof(CAAXDecodedValue) == 88U);
static_assert(sizeof(CAAXElementMeta) == 24U);
static_assert(sizeof(CAAXFrameResult) == 40U);

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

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
        const auto _ = released;
        return result;
    }

    __attribute__((locks_excluded(mutex_))) auto release_run_loop_retain() noexcept -> void {
        const CAAXObserver* _Nullable _ = [&] __attribute__((locks_excluded(mutex_))) noexcept -> CAAXObserver* _Nullable {
            const std::scoped_lock lock{mutex_};
            return std::exchange(run_loop_retain_, nil);
        }
        ();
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
    const std::shared_ptr<ObserverState> state = self.state;
    const InvalidationResult invalidation = state->begin_invalidate();
    if (!invalidation.was_started || !invalidation.observer) {
        return;
    }
    auto* const source = AXObserverGetRunLoopSource(*invalidation.observer);
    dispatch_async(dispatch_get_main_queue(), ^{
        CFRunLoopRemoveSource(CFRunLoopGetMain(), source, kCFRunLoopCommonModes);
        state->release_run_loop_retain();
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

auto filter_rows_attribute(CFArrayRef names) noexcept -> ca::CfRef<CFArrayRef> {
    const CFIndex count = CFArrayGetCount(names);
    bool has_rows = false;
    for (CFIndex index = 0; index < count; ++index) {
        const void* item = CFArrayGetValueAtIndex(names, index);
        if (item != nullptr && CFEqual(item, kAXRowsAttribute) != 0U) {
            has_rows = true;
            break;
        }
    }
    if (!has_rows) {
        return ca::CfRef<CFArrayRef>{static_cast<CFArrayRef>(CFRetain(names))};
    }
    ca::CfRef<CFMutableArrayRef> kept{CFArrayCreateMutable(kCFAllocatorDefault, count - 1, &kCFTypeArrayCallBacks)};
    if (!kept) {
        return ca::CfRef<CFArrayRef>{static_cast<CFArrayRef>(CFRetain(names))};
    }
    for (CFIndex index = 0; index < count; ++index) {
        const void* item = CFArrayGetValueAtIndex(names, index);
        if (item != nullptr && CFEqual(item, kAXRowsAttribute) == 0U) {
            CFArrayAppendValue(kept.get(), item);
        }
    }
    return ca::CfRef<CFArrayRef>{kept.release()};
}

auto is_answered(AXError error) noexcept -> bool { return error == kAXErrorSuccess || error == kAXErrorFailure || error == kAXErrorAttributeUnsupported || error == kAXErrorActionUnsupported; }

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
    CAAXFrameResult result{.frame = CGRectZero, .error = kAXErrorSuccess, .hasFrame = 0U};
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
            result.hasFrame = 1U;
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
        CAAXElementMeta meta{
            .rowCount = 0,
            .window = kCGNullWindowID,
            .error = kAXErrorSuccess,
            .settable = -1,
            .flags = 0U,
        };
        ca::CfRef<CFArrayRef> raw_names;
        meta.error = AXUIElementCopyAttributeNames(element, std::out_ptr(raw_names));
        if (meta.error != kAXErrorSuccess || !raw_names) {
            return meta;
        }
        const ca::CfRef<CFArrayRef> names = filter_rows_attribute(raw_names.get());
        ca::CfRef<CFArrayRef> values;
        meta.error = AXUIElementCopyMultipleAttributeValues(element, names.get(), 0U, std::out_ptr(values));
        if (meta.error != kAXErrorSuccess || !values) {
            return meta;
        }
        CFStringRef _Nullable role = nullptr;
        const CFIndex count = std::min(CFArrayGetCount(names.get()), CFArrayGetCount(values.get()));
        for (CFIndex index = 0; index < count; ++index) {
            const auto name = static_cast<CFStringRef>(CFArrayGetValueAtIndex(names.get(), index));
            const CFTypeRef value = CFArrayGetValueAtIndex(values.get(), index);
            if (name == nullptr || value == nullptr || is_absent_ax_error(value)) {
                continue;
            }
            if (role == nullptr && CFEqual(name, kAXRoleAttribute) != 0U && CFGetTypeID(value) == CFStringGetTypeID()) {
                role = static_cast<CFStringRef>(value);
            }
            on_attribute((__bridge NSAccessibilityAttributeName)name, (__bridge id)value);
        }
        ca::CfRef<CFArrayRef> actions;
        const AXError action_error = AXUIElementCopyActionNames(element, std::out_ptr(actions));
        if (!is_answered(action_error)) {
            meta.error = action_error;
            return meta;
        }
        if (action_error == kAXErrorSuccess && actions) {
            const CFIndex action_count = CFArrayGetCount(actions.get());
            for (CFIndex index = 0; index < action_count; ++index) {
                const auto action_cf = static_cast<CFStringRef>(CFArrayGetValueAtIndex(actions.get(), index));
                if (action_cf == nullptr) {
                    continue;
                }
                const auto action = (__bridge NSAccessibilityActionName)action_cf;
                NSString* _Nullable desc = nil;
                if (meta.error == kAXErrorSuccess && needs_description(action)) {
                    ca::CfRef<CFStringRef> raw_desc;
                    const AXError desc_error = AXUIElementCopyActionDescription(element, action_cf, std::out_ptr(raw_desc));
                    if (desc_error == kAXErrorSuccess && raw_desc) {
                        desc = static_cast<NSString*>(bridge_release(std::move(raw_desc)));
                    } else if (desc_error == kAXErrorCannotComplete) {
                        meta.error = desc_error;
                    }
                }
                on_action(action, desc);
            }
        }
        if (meta.error == kAXErrorSuccess && cf_string_in(role, {kAXTextFieldRole, kAXTextAreaRole})) {
            Boolean writable = 0U;
            const AXError settable_error = AXUIElementIsAttributeSettable(element, kAXValueAttribute, &writable);
            if (settable_error == kAXErrorSuccess) {
                meta.settable = writable != 0U ? 1 : 0;
            } else if (settable_error == kAXErrorCannotComplete) {
                meta.error = settable_error;
            }
        }
        if (meta.error == kAXErrorSuccess && cf_string_in(role, {kAXTableRole, kAXOutlineRole, kAXListRole, kAXBrowserRole, kAXGridRole})) {
            CFIndex row_count = 0;
            const AXError count_error = AXUIElementGetAttributeValueCount(element, kAXRowsAttribute, &row_count);
            if (count_error == kAXErrorSuccess) {
                meta.rowCount = static_cast<std::int64_t>(row_count);
                meta.flags |= kCAAXMetaHasRowCount;
            } else if (count_error == kAXErrorCannotComplete) {
                meta.error = count_error;
            }
        }
        if (meta.error == kAXErrorSuccess && cf_string_in(role, {kAXWindowRole, kAXSheetRole, kAXDrawerRole, kAXPopoverRole})) {
            CGWindowID window = kCGNullWindowID;
            if (_AXUIElementGetWindow(element, &window) == kAXErrorSuccess) {
                meta.window = window;
                meta.flags |= kCAAXMetaHasWindow;
            }
        }
        return meta;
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
