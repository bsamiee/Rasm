#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#if defined(__has_feature) && __has_feature(modules)
@import SPI.HIServices;
#else
#import <HIServices.h>
#endif

#include <algorithm>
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

static_assert(sizeof(CAAXElementMeta) == 24U);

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
                                                               on_action(name, error == kAXErrorSuccess && description ? static_cast<NSString*>(CFBridgingRelease(description.release())) : nil);
                                                               return error == kAXErrorCannotComplete ? error : state;
                                                           })
                                  : kAXErrorSuccess;
    return described == kAXErrorSuccess ? std::expected<void, AXError>{} : std::unexpected{described};
}

auto read_role_fact(AXUIElementRef element, RoleFact fact) noexcept -> CAAXElementMeta {
    const auto reported = [](AXError error) noexcept { return error == kAXErrorCannotComplete ? error : kAXErrorSuccess; };
    switch (fact) {
    case RoleFact::None:
        return CAAXElementMeta{.row_count = 0, .window = kCGNullWindowID, .error = kAXErrorSuccess, .flags = 0U, .settable = false};
    case RoleFact::Settable: {
        Boolean writable = 0U;
        const AXError error = AXUIElementIsAttributeSettable(element, kAXValueAttribute, &writable);
        const bool answered = error == kAXErrorSuccess;
        return CAAXElementMeta{.row_count = 0, .window = kCGNullWindowID, .error = reported(error), .flags = answered ? CAAXElementMetaFlagsHasSettable : 0U, .settable = answered && writable != 0U};
    }
    case RoleFact::Rows: {
        CFIndex rows = 0;
        const AXError error = AXUIElementGetAttributeValueCount(element, kAXRowsAttribute, &rows);
        const bool counted = error == kAXErrorSuccess;
        return CAAXElementMeta{.row_count = counted ? rows : 0, .window = kCGNullWindowID, .error = reported(error), .flags = counted ? CAAXElementMetaFlagsHasRowCount : 0U, .settable = false};
    }
    case RoleFact::Window: {
        CGWindowID window = kCGNullWindowID;
        const bool found = _AXUIElementGetWindow(element, &window) == kAXErrorSuccess;
        return CAAXElementMeta{.row_count = 0, .window = found ? window : kCGNullWindowID, .error = kAXErrorSuccess, .flags = found ? CAAXElementMetaFlagsHasWindow : 0U, .settable = false};
    }
    }
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" CAAXElementMeta ca_ax_read_element(AXUIElementRef element,
                                              void(CF_NOESCAPE ^ on_attribute)(NSAccessibilityAttributeName name, id value),
                                              void(CF_NOESCAPE ^ on_action)(NSAccessibilityActionName action, NSString* _Nullable description),
                                              bool(CF_NOESCAPE ^ needs_description)(NSAccessibilityActionName action)) noexcept {
    @autoreleasepool {
        const auto fact =
            read_attributes(element, on_attribute).and_then([&](RoleFact read) { return read_actions(element, on_action, needs_description).transform([read] noexcept { return read; }); });
        return fact ? read_role_fact(element, *fact) : CAAXElementMeta{.row_count = 0, .window = kCGNullWindowID, .error = fact.error(), .flags = 0U, .settable = false};
    }
}
