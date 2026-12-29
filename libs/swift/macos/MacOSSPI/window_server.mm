#include "window_server.h"

#include <CoreFoundation/CFArray.h>
#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFDictionary.h>
#include <CoreFoundation/CFNumber.h>
#include <CoreGraphics/CGError.h>
#include <CoreGraphics/CGEventTypes.h>
#include <CoreGraphics/CGWindow.h>
#import <Foundation/NSArray.h>
#import <Foundation/NSDictionary.h>
#import <Foundation/NSObjCRuntime.h>
#import <Foundation/NSObject.h>
#import <Foundation/NSString.h>
#import <Foundation/NSUUID.h>
#import <Foundation/NSValue.h>
#include <os/log.h>

#include <algorithm>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <exception>
#include <functional>
#include <optional>
#include <span>
#include <type_traits>
#include <utility>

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

@interface SLSBridgedCopySpacesForWindowsOperation : NSObject
- (nullable instancetype)initWithOptions:(std::uint32_t)options windows:(NSArray<NSNumber*>*)windows;
@end

@interface SLSBridgedCopySpacesOperation : NSObject
- (nullable instancetype)initWithOptions:(std::uint32_t)options;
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
[[clang::weak_import]] void SLSAddWindowsToSpaces(std::int32_t connection, NSArray<NSNumber*>* windows, NSArray<NSNumber*>* spaces);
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

template <std::invocable Operation>
auto contain(const std::invoke_result_t<Operation> fallback, Operation&& operation) noexcept -> std::invoke_result_t<Operation> {
    @autoreleasepool {
        try {
            @try {
                return std::invoke(std::forward<Operation>(operation));
            } @catch (id exception) {
                os_log_fault(OS_LOG_DEFAULT, "%{public}@", exception);
            }
        } catch (const std::exception& exception) {
            os_log_fault(OS_LOG_DEFAULT, "%{public}@", [NSString stringWithUTF8String:exception.what()]);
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

// --- [SPACES]

namespace {

#pragma clang unsafe_buffer_usage begin

template <std::unsigned_integral Number>
auto counted(const Number* const _Nullable items [[clang::lifetimebound]], const std::size_t count) noexcept -> std::optional<std::span<const Number>> {
    return items != nullptr ? std::optional{std::span{items, count}} : count == 0 ? std::optional{std::span<const Number>{}} : std::nullopt;
}

#pragma clang unsafe_buffer_usage end

template <std::unsigned_integral Number>
auto boxed(const std::span<const Number> items) -> NSArray<NSNumber*>* {
    const auto collect = [&] -> NSArray<NSNumber*>* {
        NSMutableArray<NSNumber*>* const numbers = [NSMutableArray arrayWithCapacity:items.size()];
        std::ranges::for_each(items, [numbers](const Number value) { [numbers addObject:@(value)]; });
        return numbers;
    };
    return items.empty() ? @[] : items.size() == 1 ? @[ @(items.front()) ] : collect();
}

auto main_bridge() -> SLSWindowManagementFallbackBridge* _Nullable {
    [[clang::no_destroy]] static SLSWindowManagementFallbackBridge* const bridge = [SLSWindowManagementFallbackBridge new];
    return bridge;
}

template <typename Operation, typename Result = std::invoke_result_t<const Operation&, SLSWindowManagementFallbackBridge*>>
auto with_bridge(const std::optional<std::int32_t> connection, const Operation& operation) -> Result {
    const auto main = &sls_main_connection_id != nullptr ? sls_main_connection_id() : 0;
    const bool is_main = main > 0 && connection.value_or(main) == main;
    SLSWindowManagementFallbackBridge* const bridge = is_main && SLSWindowManagementFallbackBridge.class != Nil ? main_bridge() : nil;
    const auto invoke = [&] {
        @synchronized(bridge) {
            return operation(bridge);
        }
    };
    return bridge != nil ? invoke() : Result{};
}

template <typename Kind>
auto snapshot(NSObject* const _Nullable reply) {
    return static_cast<Kind*>([reply isKindOfClass:[Kind class]] ? [reply copy] : nil);
}

auto bridge_numbers(const id<SLSWindowManagementResult> _Nullable result) -> NSArray<NSNumber*>* _Nullable { return [result respondsToSelector:@selector(numbers)] ? [result numbers] : nil; }

auto identifiers(NSObject* const _Nullable reply) -> NSArray<NSNumber*>* _Nullable {
    const auto values = snapshot<NSArray<NSNumber*>>(reply);
    const auto malformed = ^BOOL(NSNumber* value, NSUInteger, BOOL*) {
        const bool numeric = [value isKindOfClass:NSNumber.class] && CFGetTypeID((__bridge CFTypeRef)value) != CFBooleanGetTypeID();
        const auto identifier = numeric ? value.unsignedLongLongValue : 0ULL;
        return identifier == 0 || ![value isEqualToNumber:@(identifier)];
    };
    return [values indexOfObjectPassingTest:malformed] == NSNotFound ? values : nil;
}

#define SLS_SUPPORTS(name, initializer) [SLSBridged##name##Operation instancesRespondToSelector:@selector(initializer)]
#define SLS_OPERATION(name, initializer) (SLS_SUPPORTS(name, initializer) ? [SLSBridged##name##Operation alloc] : nil)

struct Spaces {
    std::int32_t connection;
    skylight_space_backend backend = skylight_space_backend_preferred;
    std::span<const CGWindowID> targets{};

    static auto status(std::invocable auto operation) -> CGError { return operation(); }

    static auto status(std::invocable auto operation) -> CGError
        requires std::is_void_v<std::invoke_result_t<decltype(operation)>>
    {
        operation();
        return kCGErrorSuccess;
    }

    auto owns_targets() const -> bool {
        return std::ranges::all_of(targets, [this](const CGWindowID window) {
            std::int32_t owner = 0;
            return &sls_get_window_owner != nullptr && sls_get_window_owner(connection, window, &owner) == kCGErrorSuccess && owner == connection;
        });
    }

    template <typename... Arguments>
    auto submit(std::invocable<std::int32_t, Arguments...> auto native, std::invocable auto make_operation, const Arguments... arguments) const -> CGError {
        const auto bridged = [&](SLSWindowManagementFallbackBridge* bridge) {
            NSObject* const operation = [bridge respondsToSelector:@selector(performAsynchronousBridgedWindowManagementOperation:)] ? make_operation() : nil;
            SLSWindowManagementFallbackBridge* const recipient = operation != nil ? bridge : nil;
            [recipient performAsynchronousBridgedWindowManagementOperation:operation];
            return recipient != nil;
        };
        const auto direct = [&] {
            return backend != skylight_space_backend_fallback && native != nullptr && owns_targets() ? status([&] { return native(connection, arguments...); }) : kCGErrorNotImplemented;
        };
        return connection <= 0 ? kCGErrorIllegalArgument : backend != skylight_space_backend_native && with_bridge(connection, bridged) ? kCGErrorSuccess : direct();
    }

    template <std::invocable<id<SLSWindowManagementResult>> Extract, typename Result = std::invoke_result_t<Extract, id<SLSWindowManagementResult>>, typename... Arguments>
    auto read(std::invocable<std::int32_t, Arguments...> auto native, std::invocable auto make_operation, Extract extract, auto decode, const Arguments... arguments) const -> Result {
        const auto bridged = [&](SLSWindowManagementFallbackBridge* bridge) -> Result {
            NSObject* const operation = [bridge respondsToSelector:@selector(performSynchronousBridgedWindowManagementOperation:)] ? make_operation() : nil;
            return operation == nil ? Result{} : decode(extract([bridge performSynchronousBridgedWindowManagementOperation:operation]));
        };
        const auto read_on_main = [&] { return with_bridge(std::nullopt, bridged); };
        const auto direct = [&] -> Result { return native != nullptr ? Result{decode(native(connection, arguments...))} : Result{}; };
        const bool prefer_bridge = backend == skylight_space_backend_fallback;
        const auto answer = prefer_bridge ? read_on_main() : direct();
        return answer ? answer : prefer_bridge ? direct() : read_on_main();
    }

    auto exists(const std::uint64_t space) const -> std::optional<bool> {
        NSArray<NSNumber*>* const present = ids(skylight_space_scope_all);
        return present == nil ? std::nullopt : std::make_optional<bool>([present containsObject:@(space)]);
    }

    auto ids(const std::uint32_t options) const -> NSArray<NSNumber*>* _Nullable {
        return read(&SLSCopySpaces, [&] { return [SLS_OPERATION(CopySpaces, initWithOptions:) initWithOptions:options]; }, bridge_numbers, identifiers, options);
    }

    auto level(const std::uint64_t space) const -> std::optional<std::int32_t> {
        const auto extract = [](id<SLSWindowManagementResult> _Nullable result) { return [result respondsToSelector:@selector(int32Value)] ? std::optional{[result int32Value]} : std::nullopt; };
        return read(&SLSSpaceGetAbsoluteLevel, [&] { return [SLS_OPERATION(SpaceGetAbsoluteLevel, initWithSpaceID:) initWithSpaceID:space]; }, extract, std::identity{}, space);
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
            return [SLS_OPERATION(CopyWindowsWithOptionsAndTags, initWithOwner:spaces:options:setTags:clearedTags:) initWithOwner:owner
                                                                                                                           spaces:spaces
                                                                                                                          options:all_windows
                                                                                                                          setTags:&set_tags
                                                                                                                      clearedTags:&clear_tags];
        };
        NSArray<NSNumber*>* const windows = read(&SLSCopyWindowsWithOptionsAndTags, request, bridge_numbers, snapshot<NSArray<NSNumber*>>, owner, spaces, all_windows, &set_tags, &clear_tags);
        return windows != nil && windows.count == 0;
    }

    auto submit_removal(const std::uint64_t space) const -> CGError {
        const auto operation = [&] { return [SLS_OPERATION(SpaceDestroy, initWithSpaceID:) initWithSpaceID:space]; };
        const auto available = &SLSSpaceDestroy != nullptr ? skylight_space_backend_native : skylight_space_backend_fallback;
        return Spaces{.connection = connection, .backend = backend == skylight_space_backend_preferred ? available : backend}.submit(&SLSSpaceDestroy, operation, space);
    }

    auto create(const std::uint32_t type, const pid_t dock, const CFDictionaryRef supplied, NSString* const _Nullable marker, NSNumber* const _Nullable reuse) const -> skylight_owned_space {
        const bool unmanaged = type == skylight_space_unmanaged;
        const auto options = static_cast<std::uint32_t>(unmanaged);
        NSMutableDictionary* const values = [NSMutableDictionary dictionary];
        values[@"uuid"] = marker != nil ? marker : NSUUID.UUID.UUIDString;
        values[@"dockPID"] = unmanaged ? nil : @(dock);
        values[@"canReuse"] = reuse;
        [values addEntriesFromDictionary:(__bridge NSDictionary*)supplied];
        values[@"type"] = @(type);
        const auto bridged = [&](SLSWindowManagementFallbackBridge* bridge) {
            NSObject* const operation = [SLS_OPERATION(SpaceCreate, initWithOptions:values:) initWithOptions:options values:values];
            const id<SLSWindowManagementResult> result = operation == nil ? nil : [bridge performSynchronousBridgedWindowManagementOperation:operation];
            return [result respondsToSelector:@selector(spaceID)] ? [result spaceID] : std::uint64_t{0};
        };
        const bool fallback = backend == skylight_space_backend_fallback;
        const auto space = fallback ? with_bridge(connection, bridged) : SLSSpaceCreate(connection, options, (__bridge CFDictionaryRef)values);
        return {.space_id = space, .connection = connection, .bridged = fallback};
    }

    auto configure(const std::uint64_t space, const std::int32_t level, NSString* const _Nullable marker) const -> CGError {
        const auto writer = [&](const bool direct) {
            return Spaces{.connection = connection, .backend = direct && backend == skylight_space_backend_native ? backend : skylight_space_backend_preferred};
        };
        const auto raise = [&] { return [SLS_OPERATION(SpaceSetAbsoluteLevel, initWithSpaceID:level:) initWithSpaceID:space level:level]; };
        const auto raised = writer(&sls_space_set_absolute_level != nullptr).submit(&sls_space_set_absolute_level, raise, space, level);
        const auto identify = [&](NSString* title) {
            const auto operation = [&] { return [SLS_OPERATION(SpaceSetName, initWithSpaceID:name:) initWithSpaceID:space name:title]; };
            return writer(&SLSSpaceSetName != nullptr).submit(&SLSSpaceSetName, operation, space, title);
        };
        return raised == kCGErrorSuccess && marker != nil ? identify(marker) : raised;
    }
};

auto change_membership(const std::int32_t connection, const skylight_space_backend backend, const std::optional<std::span<const CGWindowID>> targets, const auto& submit) noexcept -> CGError {
    const auto invoke = [&] { return submit(Spaces{.connection = connection, .backend = backend, .targets = *targets}, boxed(*targets)); };
    return targets ? contain(kCGErrorCannotComplete, invoke) : kCGErrorIllegalArgument;
}

enum class Space_use : std::uint8_t { managed, unmanaged, native, binding, parking };

auto creator(const std::int32_t connection, const Space_use use) -> std::optional<Spaces> {
    const auto [reads, writes] = with_bridge(connection, [](SLSWindowManagementFallbackBridge* bridge) {
        return std::pair {
            [bridge respondsToSelector:@selector(performSynchronousBridgedWindowManagementOperation:)], [bridge respondsToSelector:@selector(performAsynchronousBridgedWindowManagementOperation:)]
        };
    });
    const bool can_observe = &SLSCopySpaces != nullptr || (reads && SLS_SUPPORTS(CopySpaces, initWithOptions:));
    const bool can_configure = use == Space_use::managed || use == Space_use::native
                               || ((&sls_space_set_absolute_level != nullptr || (writes && SLS_SUPPORTS(SpaceSetAbsoluteLevel, initWithSpaceID:level:)))
                                   && (&SLSSpaceGetAbsoluteLevel != nullptr || (reads && SLS_SUPPORTS(SpaceGetAbsoluteLevel, initWithSpaceID:))));
    const bool can_recover =
        use != Space_use::parking
        || ((&SLSSpaceSetName != nullptr || (writes && SLS_SUPPORTS(SpaceSetName, initWithSpaceID:name:))) && (&SLSSpaceCopyName != nullptr || (reads && SLS_SUPPORTS(SpaceCopyName, initWithSpaceID:)))
            && (&SLSCopyWindowsWithOptionsAndTags != nullptr || (reads && SLS_SUPPORTS(CopyWindowsWithOptionsAndTags, initWithOwner:spaces:options:setTags:clearedTags:))));
    const bool native_binding = &SLSSpaceAddWindowsAndRemoveFromSpaces != nullptr && &sls_get_window_owner != nullptr;
    const bool bridged_binding = writes && SLS_SUPPORTS(SpaceAddWindowsAndRemoveFromSpaces, initWithSpaceID:windows:options:);
    const bool can_bind = (use != Space_use::binding && use != Space_use::parking)
                          || ((native_binding || bridged_binding) && (&SLSCopySpacesForWindows != nullptr || (reads && SLS_SUPPORTS(CopySpacesForWindows, initWithOptions:windows:))));
    const bool native = &SLSSpaceCreate != nullptr && &SLSSpaceDestroy != nullptr && (use != Space_use::native || &sls_space_get_type != nullptr);
    const bool bridged = use != Space_use::native && reads && writes && SLS_SUPPORTS(SpaceCreate, initWithOptions:values:) && SLS_SUPPORTS(SpaceDestroy, initWithSpaceID:);
    const bool prefer_bridge = use == Space_use::managed || use == Space_use::parking || (use == Space_use::binding && !native_binding);
    const auto backend = bridged && (prefer_bridge || !native) ? skylight_space_backend_fallback : skylight_space_backend_native;
    return can_observe && can_configure && can_recover && can_bind && (native || bridged) ? std::optional{Spaces{.connection = connection, .backend = backend}} : std::nullopt;
}

struct Space_request {
    Space_use use;
    std::uint32_t type;
    pid_t dock{};
    std::optional<std::int32_t> level{};
    CFStringRef _Nullable recovery_name{};

    auto acquire(const std::int32_t connection, const CFDictionaryRef values, skylight_owned_space& output) const noexcept -> CGError {
        const auto create = [&](const Spaces spaces) {
            NSString* const marker = [(__bridge NSString*)recovery_name copy];
            struct Acquisition {
                skylight_owned_space space;
                ~Acquisition() noexcept { skylight_owned_space_destroy(space); }
            } pending {
                spaces.create(type, dock, values, marker, use == Space_use::native ? @YES : nil)
            };
            const auto publish = [&] {
                output = std::exchange(pending.space, {});
                return kCGErrorSuccess;
            };
            const auto space = pending.space.space_id;
            const auto configured = space == 0 ? kCGErrorCannotComplete : level ? spaces.configure(space, *level, marker) : kCGErrorSuccess;
            return configured == kCGErrorSuccess ? publish() : configured;
        };
        const bool invalid = output.space_id != 0 || connection <= 0 || (use == Space_use::managed && dock <= 0);
        return invalid ? kCGErrorIllegalArgument : contain(kCGErrorCannotComplete, [&] { return creator(connection, use).transform(create).value_or(kCGErrorNotImplemented); });
    }
};

auto space_property(const std::int32_t connection, const skylight_space_backend backend, const std::uint64_t space, auto& output, const auto read) noexcept -> CGError {
    return contain(kCGErrorFailure, [&] {
        const auto publish = [&output](const auto value) {
            output = value;
            return kCGErrorSuccess;
        };
        return std::invoke(read, Spaces{.connection = connection, .backend = backend}, space).transform(publish).value_or(kCGErrorCannotComplete);
    });
}

}

extern "C" bool skylight_unmanaged_space_is_available(const std::int32_t connection) noexcept {
    return connection > 0 && contain(false, [&] { return creator(connection, Space_use::binding).has_value(); });
}

extern "C" CGError skylight_unmanaged_space_create(const std::int32_t connection,
    const std::int32_t level,
    const CFDictionaryRef values,
    const CFStringRef _Nullable recovery_name,
    const bool requires_binding,
    skylight_owned_space* const out_space) noexcept {
    const auto use = recovery_name != nullptr ? Space_use::parking : requires_binding ? Space_use::binding : Space_use::unmanaged;
    return Space_request{.use = use, .type = skylight_space_unmanaged, .level = level, .recovery_name = recovery_name}.acquire(connection, values, *out_space);
}

extern "C" CGError skylight_managed_space_create(const std::int32_t connection, const pid_t dock_pid, const CFDictionaryRef values, skylight_owned_space* const out_space) noexcept {
    return Space_request{.use = Space_use::managed, .type = skylight_space_desktop, .dock = dock_pid}.acquire(connection, values, *out_space);
}

extern "C" CGError skylight_native_space_create(
    const std::int32_t connection, const std::uint32_t type, const pid_t dock_pid, const CFDictionaryRef values, skylight_owned_space* const out_space) noexcept {
    return Space_request{.use = Space_use::native, .type = type, .dock = dock_pid}.acquire(connection, values, *out_space);
}

extern "C" void skylight_owned_space_destroy(const skylight_owned_space space) noexcept {
    const auto backend = space.bridged ? skylight_space_backend_fallback : skylight_space_backend_native;
    const bool accepted = space.space_id == 0 || skylight_owned_space_remove(space.connection, space.space_id, backend) == kCGErrorSuccess;
    os_log_fault(accepted ? OS_LOG_DISABLED : OS_LOG_DEFAULT, "Could not submit Space removal %llu", space.space_id);
}

extern "C" CGError skylight_owned_space_remove(const std::int32_t connection, const std::uint64_t space_id, const skylight_space_backend backend) noexcept {
    const auto destroy = [&] { return Spaces{.connection = connection, .backend = backend}.submit_removal(space_id); };
    return connection <= 0 || space_id == 0 ? kCGErrorIllegalArgument : contain(kCGErrorCannotComplete, destroy);
}

extern "C" CGError skylight_park_space_destroy(const std::int32_t connection, const std::uint64_t space_id, const skylight_space_backend backend, const CFStringRef recovery_name) noexcept {
    const auto destroy = [&] {
        const Spaces spaces{.connection = connection, .backend = backend};
        const auto presence = spaces.exists(space_id);
        const bool can_remove = presence == true && [spaces.name(space_id) isEqualToString:(__bridge NSString*)recovery_name] && spaces.empty(space_id);
        return can_remove ? spaces.submit_removal(space_id) : presence == false ? kCGErrorSuccess : kCGErrorFailure;
    };
    return connection <= 0 || space_id == 0 || backend == skylight_space_backend_preferred ? kCGErrorIllegalArgument : contain(kCGErrorCannotComplete, destroy);
}

extern "C" CFStringRef _Nullable skylight_space_name_copy(const std::int32_t connection, const std::uint64_t space_id, const skylight_space_backend backend) noexcept {
    return contain(nullptr, [&] { return (__bridge_retained CFStringRef)Spaces{.connection = connection, .backend = backend}.name(space_id); });
}

extern "C" CFArrayRef _Nullable skylight_spaces_copy(const std::int32_t connection, const std::uint32_t options, const skylight_space_backend backend) noexcept {
    return contain(nullptr, [&] { return (__bridge_retained CFArrayRef)Spaces{.connection = connection, .backend = backend}.ids(options); });
}

extern "C" CGError skylight_space_level(const std::int32_t connection, const std::uint64_t space_id, const skylight_space_backend backend, std::int32_t* const out_level) noexcept {
    return space_property(connection, backend, space_id, *out_level, &Spaces::level);
}

extern "C" CGError skylight_space_exists(const std::int32_t connection, const std::uint64_t space_id, const skylight_space_backend backend, bool* const out_exists) noexcept {
    return space_property(connection, backend, space_id, *out_exists, &Spaces::exists);
}

extern "C" CGError skylight_space_add_windows(const std::int32_t connection,
    const std::uint64_t space_id,
    const CGWindowID* const _Nullable CF_NOESCAPE window_ids,
    const std::size_t count,
    const skylight_space_membership membership,
    const skylight_space_backend backend) noexcept {
    return change_membership(connection, backend, counted(window_ids, count), [&](const Spaces& route, NSArray<NSNumber*>* windows) {
        const auto operation = [&] { return [SLS_OPERATION(SpaceAddWindowsAndRemoveFromSpaces, initWithSpaceID:windows:options:) initWithSpaceID:space_id windows:windows options:membership]; };
        const bool add = membership == skylight_space_membership_adding && &SLSAddWindowsToSpaces != nullptr;
        return add ? route.submit(&SLSAddWindowsToSpaces, operation, windows, @[ @(space_id) ])
                   : route.submit(&SLSSpaceAddWindowsAndRemoveFromSpaces, operation, space_id, windows, static_cast<std::uint32_t>(membership));
    });
}

extern "C" CGError skylight_spaces_remove_windows(const std::int32_t connection,
    const CGWindowID* const _Nullable CF_NOESCAPE window_ids,
    const std::size_t window_count,
    const std::uint64_t* const _Nullable CF_NOESCAPE space_ids,
    const std::size_t space_count,
    const skylight_space_backend backend) noexcept {
    const auto sources = counted(space_ids, space_count);
    const auto submit = [&](const Spaces& route, NSArray<NSNumber*>* windows) {
        NSArray<NSNumber*>* const spaces = boxed(*sources);
        const auto operation = [&] { return [SLS_OPERATION(RemoveWindowsFromSpaces, initWithWindows:spaces:) initWithWindows:windows spaces:spaces]; };
        return route.submit(&SLSRemoveWindowsFromSpaces, operation, windows, spaces);
    };
    return sources ? change_membership(connection, backend, counted(window_ids, window_count), submit) : kCGErrorIllegalArgument;
}

extern "C" CGError skylight_managed_space_move_windows(
    const std::int32_t connection, const std::uint64_t space_id, const CGWindowID* const _Nullable CF_NOESCAPE window_ids, const std::size_t count, const bool permits_direct) noexcept {
    const auto backend = permits_direct ? skylight_space_backend_preferred : skylight_space_backend_fallback;
    return change_membership(connection, backend, counted(window_ids, count), [&](const Spaces& route, NSArray<NSNumber*>* windows) {
        const auto operation = [&] { return [SLS_OPERATION(MoveWindowsToManagedSpace, initWithWindows:spaceID:) initWithWindows:windows spaceID:space_id]; };
        return route.submit(&SLSMoveWindowsToManagedSpace, operation, windows, space_id);
    });
}

extern "C" CGError skylight_display_space_set(const std::int32_t connection, const CFStringRef display_identifier, const std::uint64_t space_id) noexcept {
    return contain(kCGErrorCannotComplete, [&] {
        NSString* const display = [(__bridge NSString*)display_identifier copy];
        const auto operation = [&] { return [SLS_OPERATION(ManagedDisplaySetCurrentSpace, initWithDisplayIdentifier:spaceID:) initWithDisplayIdentifier:display spaceID:space_id]; };
        return Spaces{.connection = connection}.submit(&SLSManagedDisplaySetCurrentSpace, operation, display, space_id);
    });
}

extern "C" CGError skylight_spaces_visibility_set(const std::int32_t connection, const std::uint64_t* const _Nullable CF_NOESCAPE space_ids, const std::size_t count, const bool visible) noexcept {
    const auto ids = counted(space_ids, count);
    const auto submit = [&] {
        NSArray<NSNumber*>* const spaces = boxed(*ids);
        const auto operation = [&]->NSObject* _Nullable {
            return visible ? [SLS_OPERATION(ShowSpaces, initWithSpaces:) initWithSpaces:spaces] : [SLS_OPERATION(HideSpaces, initWithSpaces:) initWithSpaces:spaces];
        };
        return Spaces{.connection = connection}.submit(visible ? &SLSShowSpaces : &SLSHideSpaces, operation, spaces);
    };
    return ids ? contain(kCGErrorCannotComplete, submit) : kCGErrorIllegalArgument;
}

extern "C" CFArrayRef _Nullable skylight_window_spaces_copy(
    const std::int32_t connection, const CGWindowID* const _Nullable CF_NOESCAPE window_ids, const std::size_t count, const std::uint32_t options, const skylight_space_backend backend) noexcept {
    const auto ids = counted(window_ids, count);
    const auto read = [&] {
        NSArray<NSNumber*>* const windows = boxed(*ids);
        const auto operation = [&] { return [SLS_OPERATION(CopySpacesForWindows, initWithOptions:windows:) initWithOptions:options windows:windows]; };
        const Spaces spaces{.connection = connection, .backend = backend};
        return (__bridge_retained CFArrayRef)spaces.read(&SLSCopySpacesForWindows, operation, bridge_numbers, identifiers, options, windows);
    };
    return ids ? contain(nullptr, read) : nullptr;
}

#undef SLS_OPERATION
#undef SLS_SUPPORTS

#pragma clang assume_nonnull end
