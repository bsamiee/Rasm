#include "window_server.h"

#include <algorithm>
#include <cmath>
#include <compare>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <exception>
#include <functional>
#include <iterator>
#include <optional>
#include <span>
#include <string_view>
#include <type_traits>
#include <utility>

#import <AppKit/NSCursor.h>
#import <AppKit/NSGlassEffectView.h>
#include <CoreFoundation/CFArray.h>
#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFDictionary.h>
#include <CoreFoundation/CFNumber.h>
#include <CoreGraphics/CGError.h>
#include <CoreGraphics/CGEventTypes.h>
#include <CoreGraphics/CGImage.h>
#include <CoreGraphics/CGWindow.h>
#import <Foundation/NSArray.h>
#import <Foundation/NSDictionary.h>
#import <Foundation/NSKeyValueCoding.h>
#import <Foundation/NSMethodSignature.h>
#import <Foundation/NSNull.h>
#import <Foundation/NSObjCRuntime.h>
#import <Foundation/NSObject.h>
#import <Foundation/NSString.h>
#import <Foundation/NSUUID.h>
#import <Foundation/NSValue.h>
#import <QuartzCore/CALayer.h>
#import <objc/objc.h>
#include <os/log.h>

#include "layer_surface.h"

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

__attribute__((objc_non_runtime_protocol))
@protocol SLSWindowManagementResult<NSObject>
@optional
- (std::uint64_t)spaceID;
- (nullable NSArray<NSNumber*>*)numbers;
- (std::int32_t)int32Value;
- (nullable NSString*)string;
@end

#pragma clang attribute push(__attribute__((objc_runtime_visible)), apply_to = objc_interface)

@interface SLSEventAuthenticationMessage : NSObject
+ (nullable instancetype)messageWithEventRecord:(const void*)record pid:(pid_t)pid version:(std::uint32_t)version;
@end

@interface SLSWindowManagementFallbackBridge : NSObject
- (nullable id<SLSWindowManagementResult>)performSynchronousBridgedWindowManagementOperation:(NSObject*)operation;
- (void)performAsynchronousBridgedWindowManagementOperation:(NSObject*)operation;
@end

@interface SLSBridgedSpaceCreateOperation : NSObject
- (nullable instancetype)initWithOptions:(std::uint32_t)options values:(nullable NSDictionary*)values;
@end

@interface SLSBridgedSpaceDestroyOperation : NSObject
- (nullable instancetype)initWithSpaceID:(std::uint64_t)space_id;
@end

@interface SLSBridgedSpaceSetAbsoluteLevelOperation : NSObject
- (nullable instancetype)initWithSpaceID:(std::uint64_t)space_id level:(std::int32_t)level;
@end

@interface SLSBridgedSpaceGetAbsoluteLevelOperation : NSObject
- (nullable instancetype)initWithSpaceID:(std::uint64_t)space_id;
@end

@interface SLSBridgedSpaceCopyNameOperation : NSObject
- (nullable instancetype)initWithSpaceID:(std::uint64_t)space_id;
@end

@interface SLSBridgedSpaceSetNameOperation : NSObject
- (nullable instancetype)initWithSpaceID:(std::uint64_t)space_id name:(NSString*)name;
@end

@interface SLSBridgedSpaceAddWindowsAndRemoveFromSpacesOperation : NSObject
- (nullable instancetype)initWithSpaceID:(std::uint64_t)space_id windows:(NSArray<NSNumber*>*)windows options:(std::uint32_t)options;
@end

@interface SLSBridgedRemoveWindowsFromSpacesOperation : NSObject
- (nullable instancetype)initWithWindows:(NSArray<NSNumber*>*)windows spaces:(NSArray<NSNumber*>*)spaces;
@end

@interface SLSBridgedMoveWindowsToManagedSpaceOperation : NSObject
- (nullable instancetype)initWithWindows:(NSArray<NSNumber*>*)windows spaceID:(std::uint64_t)space_id;
@end

@interface SLSBridgedManagedDisplaySetCurrentSpaceOperation : NSObject
- (nullable instancetype)initWithDisplayIdentifier:(NSString*)display_identifier spaceID:(std::uint64_t)space_id;
@end

@interface SLSBridgedShowSpacesOperation : NSObject
- (nullable instancetype)initWithSpaces:(NSArray<NSNumber*>*)spaces;
@end

@interface SLSBridgedHideSpacesOperation : NSObject
- (nullable instancetype)initWithSpaces:(NSArray<NSNumber*>*)spaces;
@end

@interface SLSBridgedCopySpacesOperation : NSObject
- (nullable instancetype)initWithOptions:(std::uint32_t)options;
@end

@interface SLSBridgedCopySpacesForWindowsOperation : NSObject
- (nullable instancetype)initWithOptions:(std::uint32_t)options windows:(NSArray<NSNumber*>*)windows;
@end

@interface SLSBridgedCopyWindowsWithOptionsAndTagsOperation : NSObject
- (nullable instancetype)initWithOwner:(std::uint32_t)owner
                                spaces:(NSArray<NSNumber*>*)spaces
                               options:(std::uint32_t)options
                               setTags:(const std::uint64_t*)set_tags
                           clearedTags:(const std::uint64_t*)cleared_tags;
@end

#pragma clang attribute pop

// --- [OPERATIONS] ----------------------------------------------------------------------

extern "C" {
[[clang::weak_import, gnu::nothrow]] void SLEventSetAuthenticationMessage(CGEventRef event, SLSEventAuthenticationMessage* message);
[[clang::weak_import]] std::uint64_t SLSSpaceCreate(std::int32_t connection, std::uintptr_t options, CFDictionaryRef values);
[[clang::weak_import]] void SLSSpaceDestroy(std::int32_t connection, std::uint64_t space);
[[clang::weak_import]] std::int32_t SLSSpaceGetAbsoluteLevel(std::int32_t connection, std::uint64_t space);
[[clang::weak_import]] NSString* _Nullable SLSSpaceCopyName(std::int32_t connection, std::uint64_t space) NS_RETURNS_RETAINED;
[[clang::weak_import]] CGError SLSSpaceSetName(std::int32_t connection, std::uint64_t space, NSString* name);
[[clang::weak_import]] void SLSSpaceAddWindowsAndRemoveFromSpaces(std::int32_t connection, std::uint64_t space, NSArray<NSNumber*>* windows, std::uint32_t options);
[[clang::weak_import]] void SLSRemoveWindowsFromSpaces(std::int32_t connection, NSArray<NSNumber*>* windows, NSArray<NSNumber*>* spaces);
[[clang::weak_import]] void SLSMoveWindowsToManagedSpace(std::int32_t connection, NSArray<NSNumber*>* windows, std::uint64_t space);
[[clang::weak_import]] void SLSManagedDisplaySetCurrentSpace(std::int32_t connection, NSString* display, std::uint64_t space);
[[clang::weak_import]] void SLSShowSpaces(std::int32_t connection, NSArray<NSNumber*>* spaces);
[[clang::weak_import]] void SLSHideSpaces(std::int32_t connection, NSArray<NSNumber*>* spaces);
[[clang::weak_import]] NSArray<NSNumber*>* _Nullable SLSCopySpaces(std::int32_t connection, std::uint32_t options) NS_RETURNS_RETAINED;
[[clang::weak_import]] NSArray<NSNumber*>* _Nullable SLSCopySpacesForWindows(std::int32_t connection, std::uint32_t options, NSArray<NSNumber*>* windows) NS_RETURNS_RETAINED;

[[clang::weak_import]] NSArray<NSNumber*>* _Nullable SLSCopyWindowsWithOptionsAndTags(
    std::int32_t connection, std::uint32_t owner, NSArray<NSNumber*>* spaces, std::uint32_t options, std::uint64_t* set_tags, std::uint64_t* clear_tags) NS_RETURNS_RETAINED;
}

namespace {

template <typename Operation, typename... Arguments>
    requires std::invocable<Operation, Arguments...>
auto contain(const std::invoke_result_t<Operation, Arguments...> fallback, Operation&& operation, Arguments&&... arguments) noexcept -> std::invoke_result_t<Operation, Arguments...> {
    @autoreleasepool {
        try {
            return std::invoke(std::forward<Operation>(operation), std::forward<Arguments>(arguments)...);
        } catch (id __unsafe_unretained exception) {
            os_log_fault(OS_LOG_DEFAULT, "%{public}@", exception);
        } catch (const std::exception& exception) {
            os_log_fault(OS_LOG_DEFAULT, "%{public}@", @(exception.what()));
        } catch (...) {
            os_log_fault(OS_LOG_DEFAULT, "Unknown window server exception");
        }
        return fallback;
    }
}

}

// --- [EVENTS]

extern "C" bool skylight_event_authenticate(const CGEventRef event, const pid_t pid, const std::uint32_t version) noexcept {
    return contain(false, [&] {
        [[clang::no_destroy]] static const Class issuer =
            &sl_event_record_pointer != nullptr && &SLEventSetAuthenticationMessage != nullptr && [SLSEventAuthenticationMessage respondsToSelector:@selector(messageWithEventRecord:pid:version:)]
                ? SLSEventAuthenticationMessage.class
                : Nil;
        const void* const record = issuer != Nil ? sl_event_record_pointer(event) : nullptr;
        const auto authenticate = [event](SLSEventAuthenticationMessage* message) {
            SLEventSetAuthenticationMessage(event, message);
            return true;
        };
        SLSEventAuthenticationMessage* const message = record != nullptr ? [issuer messageWithEventRecord:record pid:pid version:version] : nil;
        return message != nil && authenticate(message);
    });
}

// --- [PROPERTIES]

namespace {

template <typename Value>
auto encoding() -> std::string_view {
    return std::data(@encode(Value));
}

template <typename Value>
auto returns_value(NSMethodSignature* const _Nullable method) -> bool {
    return method.numberOfArguments == 2 && method.methodReturnLength == sizeof(Value) && method.methodReturnType == encoding<Value>();
}

template <typename Value>
auto has_property(const Class type, const SEL getter, const SEL setter) noexcept -> bool {
    return contain(false, [&] {
        NSMethodSignature* const write = [type instanceMethodSignatureForSelector:setter];
        return [type instancesRespondToSelector:getter] && [type instancesRespondToSelector:setter] && returns_value<Value>([type instanceMethodSignatureForSelector:getter])
               && write.numberOfArguments == 3 && write.methodReturnType == encoding<void>() && [write getArgumentTypeAtIndex:2] == encoding<Value>();
    });
}

}

extern "C" bool ca_layer_has_corner_radii() noexcept { return has_property<CACornerRadii>(CALayer.class, @selector(cornerRadii), @selector(setCornerRadii:)); }

extern "C" bool glass_effect_view_has_variant() noexcept { return has_property<NSInteger>(NSGlassEffectView.class, @selector(_variant), @selector(set_variant:)); }

@interface NSCursor (MacOSSPI)
- (NSInteger)_coreCursorType;
@end

extern "C" bool core_cursor_type(NSCursor* const cursor, NSInteger* const CF_NOESCAPE result) noexcept {
    return contain(false, [&] {
        const SEL getter = @selector(_coreCursorType);
        NSMethodSignature* const signature = [cursor respondsToSelector:getter] ? [cursor methodSignatureForSelector:getter] : nil;
        const auto read = [&] {
            *result = [cursor _coreCursorType];
            return true;
        };
        return returns_value<NSInteger>(signature) && read();
    });
}

// --- [BACKDROPS]

namespace {

auto number_for_key(CAFilter* const filter, NSString* const key) -> NSNumber* _Nullable {
    NSNumber* const value = [filter valueForKey:key];
    return [value isKindOfClass:NSNumber.class] ? value : nil;
}

auto has_mask(CAFilter* const filter) -> bool {
    NSObject* const mask = [filter valueForKey:ca_filter_input_mask_image()];
    return mask != nil && ![mask isKindOfClass:NSNull.class];
}

auto has_type(CAFilter* const _Nullable filter, NSString* const type) -> bool { return [filter respondsToSelector:@selector(type)] && [filter.type isEqualToString:type]; }

auto configured(CAFilter* const filter, NSDictionary<NSString*, NSNumber*>* const numbers, const bool masked) -> bool {
    __block bool matches = true;
    [numbers enumerateKeysAndObjectsUsingBlock:^(NSString* key, NSNumber* number, BOOL* stop) {
        NSNumber* const actual = number_for_key(filter, key);
        matches = actual != nil && std::isfinite(actual.doubleValue) && (actual.objCType == encoding<float>() ? std::is_eq(actual.floatValue <=> number.floatValue) : [actual isEqualToNumber:number]);
        *stop = !matches;
    }];
    return matches && (!masked || has_mask(filter));
}

}

extern "C" NSNumber* _Nullable ca_filter_number(CAFilter* const filter, NSString* const key) noexcept {
    return contain(nil, [&] { return number_for_key(filter, key); });
}

extern "C" bool ca_filter_has_mask(CAFilter* const filter) noexcept {
    return contain(false, [&] { return has_mask(filter); });
}

extern "C" bool ca_filter_matches(CAFilter* const filter, NSString* const type, NSDictionary<NSString*, NSNumber*>* const numbers) noexcept {
    return contain(false, [&] { return has_type(filter, type) && configured(filter, numbers, [type isEqualToString:ca_filter_variable_blur()]); });
}

extern "C" CAFilter* _Nullable ca_filter_make(NSString* const type, NSDictionary<NSString*, NSNumber*>* const numbers, const CGImageRef _Nullable mask) noexcept {
    return contain(nil, [&] {
        const bool masked = [type isEqualToString:ca_filter_variable_blur()];
        const bool accepts = masked == (mask != nullptr) && numbers[ca_filter_input_mask_image()] == nil && [CAFilter respondsToSelector:@selector(filterWithType:)] &&
                             [CAFilter instancesRespondToSelector:@selector(type)];
        CAFilter* const filter = accepts ? [CAFilter filterWithType:type] : nil;
        const auto configure = [&](CAFilter* stage) {
            [stage setValuesForKeysWithDictionary:numbers];
            CAFilter* const blur = masked ? stage : nil;
            [blur setValue:(__bridge id)mask forKey:ca_filter_input_mask_image()];
            return has_type(stage, type) && configured(stage, numbers, masked);
        };
        return has_type(filter, type) && configure(filter) ? filter : nil;
    });
}

// --- [SPACES]

namespace {

template <std::unsigned_integral Number>
auto identifiers(const Number* const _Nullable items [[clang::lifetimebound]], std::size_t count) noexcept -> std::optional<std::span<const Number>> {
#pragma clang unsafe_buffer_usage begin
    const std::span<const Number> ids{items, items != nullptr ? count : 0UZ};
#pragma clang unsafe_buffer_usage end
    return ids.size() == count && !std::ranges::contains(ids, Number{}) ? std::optional{ids} : std::nullopt;
}

template <std::unsigned_integral Number>
auto boxed(const std::span<const Number> items) -> NSArray<NSNumber*>* {
    NSMutableArray<NSNumber*>* const numbers = [NSMutableArray arrayWithCapacity:items.size()];
    std::ranges::for_each(items, [numbers](const Number value) { [numbers addObject:@(value)]; });
    return [numbers copy];
}

auto main_bridge() -> SLSWindowManagementFallbackBridge* _Nullable {
    [[clang::no_destroy]] static SLSWindowManagementFallbackBridge* const bridge = [SLSWindowManagementFallbackBridge new];
    return bridge;
}

auto with_bridge(const std::optional<std::int32_t> connection, const auto& operation) {
    const auto main = &sls_main_connection_id != nullptr ? sls_main_connection_id() : 0;
    const bool is_main = main > 0 && connection.value_or(main) == main;
    SLSWindowManagementFallbackBridge* const bridge = is_main && SLSWindowManagementFallbackBridge.class != Nil ? main_bridge() : nil;
    const auto perform = [&] {
        @synchronized(bridge) {
            return operation(bridge);
        }
    };
    return bridge != nil ? perform() : decltype(perform()){};
}

template <typename Kind>
auto snapshot(NSObject* const _Nullable reply) {
    return static_cast<Kind*>([reply isKindOfClass:[Kind class]] ? [reply copy] : nil);
}

#define SLS_SUPPORTS(name, initializer) [SLSBridged##name##Operation instancesRespondToSelector:@selector(initializer)]
#define SLS_OPERATION(name, initializer) (SLS_SUPPORTS(name, initializer) ? [SLSBridged##name##Operation alloc] : nil)

struct Spaces {
    std::int32_t connection{};
    skylight_space_backend backend = skylight_space_backend_preferred;
    std::span<const CGWindowID> targets{};

    auto owns_targets() const -> bool {
        return std::ranges::all_of(targets, [this](const CGWindowID window) {
            std::int32_t owner = 0;
            return &sls_get_window_owner != nullptr && sls_get_window_owner(connection, window, &owner) == kCGErrorSuccess && owner == connection;
        });
    }

    static auto status(std::invocable auto operation) -> CGError { return operation(); }

    static auto status(std::invocable auto operation) -> CGError
        requires std::is_void_v<std::invoke_result_t<decltype(operation)>>
    {
        operation();
        return kCGErrorSuccess;
    }

    template <typename... Arguments>
    auto submit(std::invocable<std::int32_t, Arguments...> auto native, std::invocable auto make_operation, const Arguments... arguments) const -> CGError {
        const auto bridged = [&](SLSWindowManagementFallbackBridge* bridge) {
            NSObject* const operation = [bridge respondsToSelector:@selector(performAsynchronousBridgedWindowManagementOperation:)] ? make_operation() : nil;
            SLSWindowManagementFallbackBridge* const recipient = operation != nil ? bridge : nil;
            [recipient performAsynchronousBridgedWindowManagementOperation:operation];
            return recipient != nil;
        };
        return connection <= 0                                                                     ? kCGErrorIllegalArgument
               : backend != skylight_space_backend_native && with_bridge(connection, bridged)      ? kCGErrorSuccess
               : backend != skylight_space_backend_fallback && native != nullptr && owns_targets() ? status([&] { return native(connection, arguments...); })
                                                                                                   : kCGErrorNotImplemented;
    }

    template <std::invocable<id<SLSWindowManagementResult>> Extract, typename Result = std::invoke_result_t<Extract, id<SLSWindowManagementResult>>, typename... Arguments>
    auto read(std::invocable<std::int32_t, Arguments...> auto native, std::invocable auto make_operation, Extract extract, auto decode, const Arguments... arguments) const -> Result {
        const auto bridged = [&](SLSWindowManagementFallbackBridge* bridge) -> Result {
            NSObject* const operation = [bridge respondsToSelector:@selector(performSynchronousBridgedWindowManagementOperation:)] ? make_operation() : nil;
            return operation == nil ? Result{} : decode(extract([bridge performSynchronousBridgedWindowManagementOperation:operation]));
        };
        const auto attempt = [&](const bool use_bridge) -> Result {
            return use_bridge ? with_bridge(std::nullopt, bridged) : native != nullptr ? Result{decode(native(connection, arguments...))} : Result{};
        };
        const bool prefer_bridge = backend == skylight_space_backend_fallback;
        const auto preferred = [&] {
            const auto answer = attempt(prefer_bridge);
            return answer ? answer : attempt(!prefer_bridge);
        };
        return connection > 0 ? preferred() : Result{};
    }

    template <typename... Arguments>
    auto numbers(std::invocable<std::int32_t, Arguments...> auto native, std::invocable auto make_operation, const Arguments... arguments) const -> NSArray<NSNumber*>* _Nullable {
        const auto extract = [](id<SLSWindowManagementResult> _Nullable result) { return [result respondsToSelector:@selector(numbers)] ? [result numbers] : nil; };
        const auto decode = [](NSObject* _Nullable reply)->NSArray<NSNumber*>* _Nullable {
            const auto ids = snapshot<NSArray<NSNumber*>>(reply);
            const auto invalid = ^BOOL(NSNumber* number, NSUInteger, BOOL*) {
                const auto value = (__bridge CFNumberRef)number;
                return ![number isKindOfClass:NSNumber.class] || CFGetTypeID(value) != CFNumberGetTypeID() || number.unsignedLongLongValue == 0
                       || ![number isEqualToNumber:@(number.unsignedLongLongValue)];
            };
            return [ids indexOfObjectPassingTest:invalid] == NSNotFound ? ids : nil;
        };
        return read(native, make_operation, extract, decode, arguments...);
    }

    auto level(const std::uint64_t space) const -> std::optional<std::int32_t> {
        const auto extract = [](id<SLSWindowManagementResult> _Nullable result) { return [result respondsToSelector:@selector(int32Value)] ? std::optional{[result int32Value]} : std::nullopt; };
        return read(&SLSSpaceGetAbsoluteLevel, [&] { return [SLS_OPERATION(SpaceGetAbsoluteLevel, initWithSpaceID:) initWithSpaceID:space]; }, extract, std::identity{}, space);
    }

    auto listed(const std::uint32_t options) const -> NSArray<NSNumber*>* _Nullable {
        return numbers(&SLSCopySpaces, [&] { return [SLS_OPERATION(CopySpaces, initWithOptions:) initWithOptions:options]; }, options);
    }

    auto name(const std::uint64_t space) const -> NSString* _Nullable {
        const auto extract = [](id<SLSWindowManagementResult> _Nullable result) { return [result respondsToSelector:@selector(string)] ? [result string] : nil; };
        return read(&SLSSpaceCopyName, [&] { return [SLS_OPERATION(SpaceCopyName, initWithSpaceID:) initWithSpaceID:space]; }, extract, snapshot<NSString>, space);
    }

    auto empty(const std::uint64_t space) const -> bool {
        constexpr std::uint32_t owner = 0;
        constexpr std::uint32_t all_windows = 0x7;
        std::uint64_t set_tags = 0;
        std::uint64_t clear_tags = 0;
        NSArray<NSNumber*>* const spaces = @[ @(space) ];
        const auto request = [&] {
            static constexpr std::uint64_t no_tags = 0;
            return [SLS_OPERATION(CopyWindowsWithOptionsAndTags, initWithOwner:spaces:options:setTags:clearedTags:) initWithOwner:owner
                                                                                                                           spaces:spaces
                                                                                                                          options:all_windows
                                                                                                                          setTags:&no_tags
                                                                                                                      clearedTags:&no_tags];
        };
        NSArray<NSNumber*>* const windows = numbers(&SLSCopyWindowsWithOptionsAndTags, request, owner, spaces, all_windows, &set_tags, &clear_tags);
        return windows != nil && windows.count == 0;
    }

    auto remove(const std::uint64_t space) const -> CGError {
        const auto operation = [&] { return [SLS_OPERATION(SpaceDestroy, initWithSpaceID:) initWithSpaceID:space]; };
        const auto available = &SLSSpaceDestroy != nullptr ? skylight_space_backend_native : skylight_space_backend_fallback;
        return Spaces{.connection = connection, .backend = backend == skylight_space_backend_preferred ? available : backend}.submit(&SLSSpaceDestroy, operation, space);
    }

    auto configure(const std::uint64_t space, const skylight_space_request& request, NSString* const _Nullable marker) const -> CGError {
        const auto writer = [&](const bool direct) {
            return Spaces{.connection = connection, .backend = direct && backend == skylight_space_backend_native ? backend : skylight_space_backend_preferred};
        };
        const auto raise = [&] { return [SLS_OPERATION(SpaceSetAbsoluteLevel, initWithSpaceID:level:) initWithSpaceID:space level:request.level]; };
        const auto raised = request.type == skylight_space_unmanaged && !request.is_native
                                ? writer(&sls_space_set_absolute_level != nullptr).submit(&sls_space_set_absolute_level, raise, space, request.level)
                                : kCGErrorSuccess;
        const auto identify = [&](NSString* title) {
            return writer(&SLSSpaceSetName != nullptr).submit(&SLSSpaceSetName, [&] { return [SLS_OPERATION(SpaceSetName, initWithSpaceID:name:) initWithSpaceID:space name:title]; }, space, title);
        };
        return raised == kCGErrorSuccess && marker != nil ? identify(marker) : raised;
    }
};

auto route(const std::int32_t connection, const skylight_space_request& request, const bool recovers) -> std::optional<Spaces> {
    const bool direct = &SLSSpaceCreate != nullptr && &SLSSpaceDestroy != nullptr;
    const auto [reads, writes] = with_bridge(std::nullopt, [connection](SLSWindowManagementFallbackBridge* bridge) {
        return std::pair {
            [bridge respondsToSelector:@selector(performSynchronousBridgedWindowManagementOperation:)] == YES,
                connection == sls_main_connection_id() && [bridge respondsToSelector:@selector(performAsynchronousBridgedWindowManagementOperation:)]
        };
    });
    const bool bridged = !request.is_native && reads && writes && SLS_SUPPORTS(SpaceCreate, initWithOptions:values:) && SLS_SUPPORTS(SpaceDestroy, initWithSpaceID:);
    const bool lists = &SLSCopySpaces != nullptr || (reads && SLS_SUPPORTS(CopySpaces, initWithOptions:));
    const bool levels = request.is_native || request.type != skylight_space_unmanaged
                        || ((&sls_space_set_absolute_level != nullptr || (writes && SLS_SUPPORTS(SpaceSetAbsoluteLevel, initWithSpaceID:level:)))
                            && (&SLSSpaceGetAbsoluteLevel != nullptr || (reads && SLS_SUPPORTS(SpaceGetAbsoluteLevel, initWithSpaceID:))));
    const bool names =
        !recovers
        || ((&SLSSpaceSetName != nullptr || (writes && SLS_SUPPORTS(SpaceSetName, initWithSpaceID:name:))) && (&SLSSpaceCopyName != nullptr || (reads && SLS_SUPPORTS(SpaceCopyName, initWithSpaceID:)))
            && (&SLSCopyWindowsWithOptionsAndTags != nullptr || (reads && SLS_SUPPORTS(CopyWindowsWithOptionsAndTags, initWithOwner:spaces:options:setTags:clearedTags:))));
    const bool binding =
        !request.requires_binding
        || (((&SLSSpaceAddWindowsAndRemoveFromSpaces != nullptr && &sls_get_window_owner != nullptr) || (writes && SLS_SUPPORTS(SpaceAddWindowsAndRemoveFromSpaces, initWithSpaceID:windows:options:)))
            && (&SLSCopySpacesForWindows != nullptr || (reads && SLS_SUPPORTS(CopySpacesForWindows, initWithOptions:windows:))));
    const bool prefers_bridge = recovers || request.type != skylight_space_unmanaged;
    const auto backend = bridged && (prefers_bridge || !direct) ? skylight_space_backend_fallback : skylight_space_backend_native;
    return (direct || bridged) && lists && levels && names && binding ? std::optional{Spaces{.connection = connection, .backend = backend}} : std::nullopt;
}

auto create(const Spaces& spaces, const skylight_space_request& request, const CFDictionaryRef supplied, NSString* const _Nullable marker) -> skylight_owned_space {
    const bool unmanaged = request.type == skylight_space_unmanaged;
    const auto options = static_cast<std::uint32_t>(unmanaged);
    NSMutableDictionary* const values = [(__bridge NSDictionary*)supplied mutableCopy];
    values[@"uuid"] = marker != nil ? marker : NSUUID.UUID.UUIDString;
    values[@"dockPID"] = unmanaged ? nil : @(request.dock);
    values[@"canReuse"] = request.is_native ? @YES : nil;
    values[@"type"] = @(request.type);
    const auto bridged = [&](SLSWindowManagementFallbackBridge* bridge) {
        NSObject* const operation = [SLS_OPERATION(SpaceCreate, initWithOptions:values:) initWithOptions:options values:values];
        const id<SLSWindowManagementResult> result = operation == nil ? nil : [bridge performSynchronousBridgedWindowManagementOperation:operation];
        return [result respondsToSelector:@selector(spaceID)] ? [result spaceID] : std::uint64_t{0};
    };
    const auto space = spaces.backend == skylight_space_backend_fallback ? with_bridge(spaces.connection, bridged) : SLSSpaceCreate(spaces.connection, options, (__bridge CFDictionaryRef)values);
    return {.space_id = space, .connection = spaces.connection, .backend = spaces.backend};
}

}

extern "C" bool skylight_unmanaged_space_is_available(const std::int32_t connection) noexcept {
    return connection > 0 && contain(false, [&] { return route(connection, {.type = skylight_space_unmanaged, .requires_binding = true}, false).has_value(); });
}

extern "C" CGError skylight_space_create(const std::int32_t connection,
    const skylight_space_request request,
    const CFDictionaryRef values,
    const CFStringRef _Nullable recovery_name,
    skylight_owned_space* const CF_NOESCAPE out_space) noexcept {
    const auto acquire = [&](const Spaces& spaces) {
        NSString* const marker = [(__bridge NSString*)recovery_name copy];
        struct Acquisition {
            skylight_owned_space space;
            ~Acquisition() noexcept { skylight_owned_space_destroy(space); }
        } pending{create(spaces, request, values, marker)};
        const auto publish = [&] {
            *out_space = std::exchange(pending.space, {});
            return kCGErrorSuccess;
        };
        const auto space = pending.space.space_id;
        const auto configured = space == 0 ? kCGErrorCannotComplete : spaces.configure(space, request, marker);
        return configured == kCGErrorSuccess ? publish() : configured;
    };
    const bool managed = !request.is_native && request.type != skylight_space_unmanaged;
    const bool valid = connection > 0 && out_space->space_id == 0 && (!managed || request.dock > 0);
    return valid ? contain(kCGErrorCannotComplete, [&] { return route(connection, request, recovery_name != nullptr).transform(acquire).value_or(kCGErrorNotImplemented); }) : kCGErrorIllegalArgument;
}

extern "C" void skylight_owned_space_destroy(const skylight_owned_space space) noexcept {
    const bool accepted = space.space_id == 0 || skylight_space_remove(space.connection, space.space_id, space.backend, nullptr) == kCGErrorSuccess;
    os_log_fault(accepted ? OS_LOG_DISABLED : OS_LOG_DEFAULT, "Could not submit Space removal %llu", space.space_id);
}

extern "C" CGError skylight_space_remove(const std::int32_t connection, const std::uint64_t space_id, const skylight_space_backend backend, const CFStringRef _Nullable recovery_name) noexcept {
    const auto remove = [&] {
        const Spaces spaces{.connection = connection, .backend = backend};
        const auto recover = [&] {
            NSArray<NSNumber*>* const ids = spaces.listed(skylight_space_scope_all);
            const auto owned = [&] { return [spaces.name(space_id) isEqualToString:(__bridge NSString*)recovery_name] && spaces.empty(space_id); };
            return ids == nil ? kCGErrorFailure : ![ids containsObject:@(space_id)] ? kCGErrorSuccess : owned() ? spaces.remove(space_id) : kCGErrorFailure;
        };
        return recovery_name == nullptr ? spaces.remove(space_id) : recover();
    };
    const bool valid = connection > 0 && space_id != 0 && (recovery_name == nullptr || backend != skylight_space_backend_preferred);
    return valid ? contain(kCGErrorCannotComplete, remove) : kCGErrorIllegalArgument;
}

extern "C" CFArrayRef _Nullable skylight_spaces_copy(const std::int32_t connection, const std::uint32_t options, const skylight_space_backend backend) noexcept {
    return contain(nullptr, [&] { return (__bridge_retained CFArrayRef)Spaces{.connection = connection, .backend = backend}.listed(options); });
}

extern "C" CFArrayRef _Nullable skylight_window_spaces_copy(const std::int32_t connection,
    const CGWindowID* const _Nullable CF_NOESCAPE window_ids,
    const std::size_t window_count,
    const std::uint32_t options,
    const skylight_space_backend backend) noexcept {
    const auto query = [&](std::span<const CGWindowID> targets) {
        NSArray<NSNumber*>* const windows = boxed(targets);
        const auto operation = [&] { return [SLS_OPERATION(CopySpacesForWindows, initWithOptions:windows:) initWithOptions:options windows:windows]; };
        return (__bridge_retained CFArrayRef)Spaces{.connection = connection, .backend = backend}.numbers(&SLSCopySpacesForWindows, operation, options, windows);
    };
    const auto targets = identifiers(window_ids, window_count);
    return connection > 0 && targets ? contain(nullptr, query, *targets) : nullptr;
}

extern "C" CFStringRef _Nullable skylight_space_name_copy(const std::int32_t connection, const std::uint64_t space_id, const skylight_space_backend backend) noexcept {
    return space_id != 0 ? contain(nullptr, [&] { return (__bridge_retained CFStringRef)Spaces{.connection = connection, .backend = backend}.name(space_id); }) : nullptr;
}

extern "C" bool skylight_space_level(const std::int32_t connection, const std::uint64_t space_id, const skylight_space_backend backend, std::int32_t* const CF_NOESCAPE out_level) noexcept {
    const auto level = space_id != 0 ? contain(std::nullopt, [&] { return Spaces{.connection = connection, .backend = backend}.level(space_id); }) : std::nullopt;
    return level
        .transform([out_level](const std::int32_t value) {
            *out_level = value;
            return true;
        })
        .value_or(false);
}

extern "C" CGError skylight_membership_change(const std::int32_t connection,
    const CGWindowID* const _Nullable CF_NOESCAPE window_ids,
    const std::size_t window_count,
    const std::uint64_t* const _Nullable CF_NOESCAPE space_ids,
    const std::size_t space_count,
    const skylight_space_membership membership,
    const skylight_space_backend backend) noexcept {
    const auto submit = [&](std::span<const CGWindowID> targets, std::span<const std::uint64_t> places) {
        const Spaces writer{.connection = connection, .backend = backend, .targets = targets};
        NSArray<NSNumber*>* const windows = boxed(targets);
        const auto space = places.front();
        switch (membership) {
        case skylight_space_membership_adding:
        case skylight_space_membership_replacing: {
            const std::uint32_t removed = membership == skylight_space_membership_replacing ? 0x7U : 0U;
            const auto operation = [&] { return [SLS_OPERATION(SpaceAddWindowsAndRemoveFromSpaces, initWithSpaceID:windows:options:) initWithSpaceID:space windows:windows options:removed]; };
            return writer.submit(&SLSSpaceAddWindowsAndRemoveFromSpaces, operation, space, windows, removed);
        }
        case skylight_space_membership_moving: {
            const auto move = [&] { return [SLS_OPERATION(MoveWindowsToManagedSpace, initWithWindows:spaceID:) initWithWindows:windows spaceID:space]; };
            return writer.submit(&SLSMoveWindowsToManagedSpace, move, windows, space);
        }
        case skylight_space_membership_removing: {
            NSArray<NSNumber*>* const spaces = boxed(places);
            const auto withdraw = [&] { return [SLS_OPERATION(RemoveWindowsFromSpaces, initWithWindows:spaces:) initWithWindows:windows spaces:spaces]; };
            return writer.submit(&SLSRemoveWindowsFromSpaces, withdraw, windows, spaces);
        }
        }
        return kCGErrorIllegalArgument;
    };
    const auto targets = identifiers(window_ids, window_count);
    const auto places = identifiers(space_ids, space_count);
    const bool valid = connection > 0 && targets && places && (membership == skylight_space_membership_removing ? !places->empty() : places->size() == 1);
    return !valid ? kCGErrorIllegalArgument : targets->empty() ? kCGErrorSuccess : contain(kCGErrorCannotComplete, submit, *targets, *places);
}

extern "C" CGError skylight_display_space_set(const std::int32_t connection, const CFStringRef display_identifier, const std::uint64_t space_id) noexcept {
    const auto submit = [&] {
        NSString* const display = [(__bridge NSString*)display_identifier copy];
        const auto operation = [&] { return [SLS_OPERATION(ManagedDisplaySetCurrentSpace, initWithDisplayIdentifier:spaceID:) initWithDisplayIdentifier:display spaceID:space_id]; };
        return Spaces{.connection = connection}.submit(&SLSManagedDisplaySetCurrentSpace, operation, display, space_id);
    };
    return space_id != 0 ? contain(kCGErrorCannotComplete, submit) : kCGErrorIllegalArgument;
}

extern "C" CGError skylight_spaces_visibility_set(const std::int32_t connection, const std::uint64_t* const _Nullable CF_NOESCAPE space_ids, const std::size_t count, const bool visible) noexcept {
    const auto submit = [&](std::span<const std::uint64_t> ids) {
        NSArray<NSNumber*>* const spaces = boxed(ids);
        const auto operation = [&]->NSObject* _Nullable {
            return visible ? [SLS_OPERATION(ShowSpaces, initWithSpaces:) initWithSpaces:spaces] : [SLS_OPERATION(HideSpaces, initWithSpaces:) initWithSpaces:spaces];
        };
        return Spaces{.connection = connection}.submit(visible ? &SLSShowSpaces : &SLSHideSpaces, operation, spaces);
    };
    const auto ids = identifiers(space_ids, count);
    return connection <= 0 || !ids ? kCGErrorIllegalArgument : ids->empty() ? kCGErrorSuccess : contain(kCGErrorCannotComplete, submit, *ids);
}

#undef SLS_OPERATION
#undef SLS_SUPPORTS

#pragma clang assume_nonnull end
