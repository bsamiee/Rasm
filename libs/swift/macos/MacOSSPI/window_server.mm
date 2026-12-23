#include "window_server.h"

#import <Foundation/NSArray.h>
#import <Foundation/NSDictionary.h>
#import <Foundation/NSObject.h>
#import <Foundation/NSString.h>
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
[[clang::weak_import]] std::uint64_t SLSSpaceCreate(std::int32_t connection, std::uint32_t options, NSDictionary* _Nullable values);
[[clang::weak_import]] void SLSSpaceDestroy(std::int32_t connection, std::uint64_t space);
[[clang::weak_import]] void SLSSpaceSetAbsoluteLevel(std::int32_t connection, std::uint64_t space, std::int32_t level);
[[clang::weak_import]] std::int32_t SLSSpaceGetAbsoluteLevel(std::int32_t connection, std::uint64_t space);
[[clang::weak_import]] NSString* _Nullable SLSSpaceCopyName(std::int32_t connection, std::uint64_t space) NS_RETURNS_RETAINED;
[[clang::weak_import]] void SLSSpaceSetName(std::int32_t connection, std::uint64_t space, NSString* name);
[[clang::weak_import]] void SLSSpaceAddWindowsAndRemoveFromSpaces(std::int32_t connection, std::uint64_t space, NSArray<NSNumber*>* windows, std::uint32_t options);
[[clang::weak_import]] void SLSRemoveWindowsFromSpaces(std::int32_t connection, NSArray<NSNumber*>* windows, NSArray<NSNumber*>* spaces);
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
auto counted(const Number* const _Nullable items [[clang::lifetimebound]], const std::size_t count) noexcept -> std::span<const Number> {
    return count == 0 ? std::span<const Number>{} : std::span{items, count};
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
auto with_bridge(const std::int32_t connection, const Operation& operation) -> Result {
    const bool is_main = &sls_main_connection_id != nullptr && connection == sls_main_connection_id();
    SLSWindowManagementFallbackBridge* const bridge = is_main && SLSWindowManagementFallbackBridge.class != Nil ? main_bridge() : nil;
    const auto invoke = [&] {
        @synchronized(bridge) {
            return operation(bridge);
        }
    };
    return bridge != nil ? invoke() : Result{};
}

auto numbers(const id<SLSWindowManagementResult> result) -> NSArray<NSNumber*>* _Nullable { return [result respondsToSelector:@selector(numbers)] ? [[result numbers] copy] : nil; }

struct Spaces {
    std::int32_t connection;
    skylight_space_backend backend = skylight_space_backend_preferred;

    template <typename Direct>
    auto dispatch(const bool has_native, const Direct& direct, const auto& bridged) const -> std::invoke_result_t<const Direct&> {
        const bool use_bridge = backend == skylight_space_backend_fallback || (backend == skylight_space_backend_preferred && !has_native);
        return use_bridge ? with_bridge(connection, bridged) : has_native ? direct() : std::invoke_result_t<const Direct&>{};
    }

    template <typename... Arguments>
    auto submit(std::invocable<std::int32_t, Arguments...> auto native, std::invocable auto make_operation, const Arguments... arguments) const -> bool {
        const auto direct = [&] {
            native(connection, arguments...);
            return true;
        };
        const auto bridged = [&](SLSWindowManagementFallbackBridge* bridge) {
            NSObject* const operation = [bridge respondsToSelector:@selector(performAsynchronousBridgedWindowManagementOperation:)] ? make_operation() : nil;
            SLSWindowManagementFallbackBridge* const recipient = operation != nil ? bridge : nil;
            [recipient performAsynchronousBridgedWindowManagementOperation:operation];
            return recipient != nil;
        };
        return dispatch(native != nullptr, direct, bridged);
    }

    template <std::invocable<id<SLSWindowManagementResult>> Decode, typename Result = std::invoke_result_t<Decode, id<SLSWindowManagementResult>>, typename... Arguments>
    auto query(std::invocable<std::int32_t, Arguments...> auto native, std::invocable auto make_operation, Decode decode, const Arguments... arguments) const -> Result {
        const auto bridged = [&](SLSWindowManagementFallbackBridge* bridge) -> Result {
            NSObject* const operation = [bridge respondsToSelector:@selector(performSynchronousBridgedWindowManagementOperation:)] ? make_operation() : nil;
            return operation == nil ? Result{} : decode([bridge performSynchronousBridgedWindowManagementOperation:operation]);
        };
        return dispatch(native != nullptr, [&] -> Result { return native(connection, arguments...); }, bridged);
    }

    auto exists(const std::uint64_t space) const -> std::optional<bool> {
        constexpr std::uint32_t all_spaces = 0x7;
        NSArray<NSNumber*>* const spaces = query(&SLSCopySpaces, [] { return [[SLSBridgedCopySpacesOperation alloc] initWithOptions:all_spaces]; }, numbers, all_spaces);
        return spaces == nil ? std::nullopt : std::make_optional<bool>([spaces containsObject:@(space)]);
    }

    auto level(const std::uint64_t space) const -> std::optional<std::int32_t> {
        const auto decode = [](id<SLSWindowManagementResult> result) { return [result respondsToSelector:@selector(int32Value)] ? std::optional{[result int32Value]} : std::nullopt; };
        return query(&SLSSpaceGetAbsoluteLevel, [&] { return [[SLSBridgedSpaceGetAbsoluteLevelOperation alloc] initWithSpaceID:space]; }, decode, space);
    }

    auto name(const std::uint64_t space) const -> NSString* _Nullable {
        const auto decode = [](id<SLSWindowManagementResult> result) {
            NSString* const snapshot = [result respondsToSelector:@selector(string)] ? [[result string] copy] : nil;
            return snapshot;
        };
        return query(&SLSSpaceCopyName, [&] { return [[SLSBridgedSpaceCopyNameOperation alloc] initWithSpaceID:space]; }, decode, space);
    }

    auto empty(const std::uint64_t space) const -> bool {
        constexpr std::uint32_t owner = 0;
        constexpr std::uint32_t all_windows = 0x7;
        std::uint64_t set_tags = 0;
        std::uint64_t clear_tags = 0;
        NSArray<NSNumber*>* const spaces = @[ @(space) ];
        const auto request = [&] { return [[SLSBridgedCopyWindowsWithOptionsAndTagsOperation alloc] initWithOwner:owner spaces:spaces options:all_windows setTags:&set_tags clearedTags:&clear_tags]; };
        NSArray<NSNumber*>* const windows = query(&SLSCopyWindowsWithOptionsAndTags, request, numbers, owner, spaces, all_windows, &set_tags, &clear_tags);
        return windows != nil && windows.count == 0;
    }

    auto remove(const std::uint64_t space) const -> CGError {
        const bool submitted = submit(&SLSSpaceDestroy, [&] { return [[SLSBridgedSpaceDestroyOperation alloc] initWithSpaceID:space]; }, space);
        return !submitted ? kCGErrorNotImplemented : exists(space) == false ? kCGErrorSuccess : kCGErrorCannotComplete;
    }

    auto release(const std::uint64_t space, const bool pending) const noexcept -> void {
        const auto destroy = [&] { return pending || exists(space) != false ? remove(space) : kCGErrorSuccess; };
        const auto status = space == 0 ? kCGErrorSuccess : contain(kCGErrorFailure, destroy);
        os_log_fault(status == kCGErrorSuccess ? OS_LOG_DISABLED : OS_LOG_DEFAULT, "Could not destroy space %llu (%d)", space, status);
    }

    auto create(const std::uint32_t options, const std::int32_t elevation, NSString* const _Nullable recovery_name, skylight_unmanaged_space& output) const -> CGError {
        class Pending_space {
            const Spaces& spaces_;
            std::uint64_t id_;

        public:
            Pending_space(const Spaces& spaces, const std::uint64_t space) noexcept
                : spaces_{spaces}, id_{space} {}

            Pending_space(Pending_space&&) = delete;
            auto operator=(Pending_space&&) -> Pending_space& = delete;

            ~Pending_space() noexcept { spaces_.release(id_, true); }

            auto publish(skylight_unmanaged_space& destination) noexcept -> CGError {
                destination = {.space_id = std::exchange(id_, 0), .connection = spaces_.connection, .bridged = spaces_.backend == skylight_space_backend_fallback};
                return kCGErrorSuccess;
            }
        };

        NSString* const marker = [recovery_name copy];
        const auto decode = [](id<SLSWindowManagementResult> result) { return [result respondsToSelector:@selector(spaceID)] ? [result spaceID] : std::uint64_t{0}; };
        const auto space = query(&SLSSpaceCreate, [&] { return [[SLSBridgedSpaceCreateOperation alloc] initWithOptions:options values:nil]; }, decode, options, nil);
        Pending_space pending{*this, space};
        const auto raise = [&] {
            return submit(&SLSSpaceSetAbsoluteLevel, [&] { return [[SLSBridgedSpaceSetAbsoluteLevelOperation alloc] initWithSpaceID:space level:elevation]; }, space, elevation);
        };
        const auto identify = [&] {
            return submit(&SLSSpaceSetName, [&] { return [[SLSBridgedSpaceSetNameOperation alloc] initWithSpaceID:space name:marker]; }, space, marker) && [name(space) isEqualToString:marker];
        };
        return space != 0 && raise() && exists(space) == true && level(space) == elevation && (recovery_name == nil || identify()) ? pending.publish(output) : kCGErrorCannotComplete;
    }
};

auto available_spaces(const std::int32_t connection, const bool needs_recovery) -> std::optional<Spaces> {
    const bool native = &SLSSpaceCreate != nullptr && &SLSSpaceSetAbsoluteLevel != nullptr && &SLSSpaceGetAbsoluteLevel != nullptr && &SLSSpaceDestroy != nullptr && &SLSCopySpaces != nullptr
                        && &SLSSpaceAddWindowsAndRemoveFromSpaces != nullptr && &SLSCopySpacesForWindows != nullptr
                        && (!needs_recovery || (&SLSRemoveWindowsFromSpaces != nullptr && &SLSSpaceCopyName != nullptr && &SLSSpaceSetName != nullptr && &SLSCopyWindowsWithOptionsAndTags != nullptr));
    const auto fallback = [needs_recovery](SLSWindowManagementFallbackBridge* bridge) {
        return
            [bridge respondsToSelector:@selector(performSynchronousBridgedWindowManagementOperation:)] && [bridge respondsToSelector:@selector(performAsynchronousBridgedWindowManagementOperation:)] &&
            [SLSBridgedSpaceCreateOperation instancesRespondToSelector:@selector(initWithOptions:values:)] && [SLSBridgedSpaceDestroyOperation instancesRespondToSelector:@selector(initWithSpaceID:)]
            && [SLSBridgedSpaceSetAbsoluteLevelOperation instancesRespondToSelector:@selector(initWithSpaceID:level:)] &&
            [SLSBridgedSpaceGetAbsoluteLevelOperation instancesRespondToSelector:@selector(initWithSpaceID:)] && [SLSBridgedCopySpacesOperation instancesRespondToSelector:@selector(initWithOptions:)]
            && [SLSBridgedSpaceAddWindowsAndRemoveFromSpacesOperation instancesRespondToSelector:@selector(initWithSpaceID:windows:options:)] &&
            [SLSBridgedCopySpacesForWindowsOperation instancesRespondToSelector:@selector(initWithOptions:windows:)]
            && (!needs_recovery
                || ([SLSBridgedRemoveWindowsFromSpacesOperation instancesRespondToSelector:@selector(initWithWindows:spaces:)] &&
                    [SLSBridgedSpaceCopyNameOperation instancesRespondToSelector:@selector(initWithSpaceID:)] &&
                    [SLSBridgedSpaceSetNameOperation instancesRespondToSelector:@selector(initWithSpaceID:name:)] &&
                    [SLSBridgedCopyWindowsWithOptionsAndTagsOperation instancesRespondToSelector:@selector(initWithOwner:spaces:options:setTags:clearedTags:)]));
    };
    return native                              ? std::optional{Spaces{.connection = connection, .backend = skylight_space_backend_native}}
           : with_bridge(connection, fallback) ? std::optional{Spaces{.connection = connection, .backend = skylight_space_backend_fallback}}
                                               : std::nullopt;
}

}

extern "C" bool skylight_unmanaged_space_is_available(const std::int32_t connection) noexcept {
    return connection > 0 && contain(false, [&] { return available_spaces(connection, false).has_value(); });
}

extern "C" CGError skylight_unmanaged_space_create(
    const std::int32_t connection, const std::uint32_t options, const std::int32_t level, const CFStringRef _Nullable recovery_name, skylight_unmanaged_space* const out_space) noexcept {
    return contain(kCGErrorFailure, [&] {
        return out_space->space_id != 0 || connection <= 0 ? kCGErrorIllegalArgument
                                                           : available_spaces(connection, recovery_name != nullptr)
                                                                 .transform([&](const Spaces spaces) { return spaces.create(options, level, (__bridge NSString*)recovery_name, *out_space); })
                                                                 .value_or(kCGErrorNotImplemented);
    });
}

extern "C" void skylight_unmanaged_space_destroy(const skylight_unmanaged_space space) noexcept {
    Spaces{.connection = space.connection, .backend = space.bridged ? skylight_space_backend_fallback : skylight_space_backend_native}.release(space.space_id, false);
}

extern "C" CGError skylight_park_space_destroy(const std::int32_t connection, const std::uint64_t space_id, const skylight_space_backend backend, const CFStringRef recovery_name) noexcept {
    const auto destroy = [&] {
        const Spaces spaces{.connection = connection, .backend = backend};
        const auto presence = spaces.exists(space_id);
        const bool can_remove = presence == true && [spaces.name(space_id) isEqualToString:(__bridge NSString*)recovery_name] && spaces.empty(space_id);
        return presence == false ? kCGErrorSuccess : can_remove ? spaces.remove(space_id) : kCGErrorCannotComplete;
    };
    return connection <= 0 || space_id == 0 || backend == skylight_space_backend_preferred ? kCGErrorIllegalArgument : contain(kCGErrorFailure, destroy);
}

extern "C" CFStringRef _Nullable skylight_space_name_copy(const std::int32_t connection, const std::uint64_t space_id, const skylight_space_backend backend) noexcept {
    return contain(nullptr, [&] { return (__bridge_retained CFStringRef)Spaces{.connection = connection, .backend = backend}.name(space_id); });
}

extern "C" CGError skylight_space_exists(const std::int32_t connection, const std::uint64_t space_id, const skylight_space_backend backend, bool* const out_exists) noexcept {
    return contain(kCGErrorFailure, [&] {
        return Spaces{.connection = connection, .backend = backend}
            .exists(space_id)
            .transform([out_exists](const bool value) {
                *out_exists = value;
                return kCGErrorSuccess;
            })
            .value_or(kCGErrorCannotComplete);
    });
}

extern "C" bool skylight_space_add_windows(const std::int32_t connection,
    const std::uint64_t space_id,
    const CGWindowID* const _Nullable CF_NOESCAPE window_ids,
    const std::size_t count,
    const std::uint32_t options,
    const skylight_space_backend backend) noexcept {
    return contain(false, [&] {
        NSArray<NSNumber*>* const windows = boxed(counted(window_ids, count));
        const auto operation = [&] { return [[SLSBridgedSpaceAddWindowsAndRemoveFromSpacesOperation alloc] initWithSpaceID:space_id windows:windows options:options]; };
        return Spaces{.connection = connection, .backend = backend}.submit(&SLSSpaceAddWindowsAndRemoveFromSpaces, operation, space_id, windows, options);
    });
}

extern "C" bool skylight_spaces_remove_windows(const std::int32_t connection,
    const CGWindowID* const _Nullable CF_NOESCAPE window_ids,
    const std::size_t window_count,
    const std::uint64_t* const _Nullable CF_NOESCAPE space_ids,
    const std::size_t space_count,
    const skylight_space_backend backend) noexcept {
    return contain(false, [&] {
        NSArray<NSNumber*>* const windows = boxed(counted(window_ids, window_count));
        NSArray<NSNumber*>* const spaces = boxed(counted(space_ids, space_count));
        const auto operation = [&] { return [[SLSBridgedRemoveWindowsFromSpacesOperation alloc] initWithWindows:windows spaces:spaces]; };
        return Spaces{.connection = connection, .backend = backend}.submit(&SLSRemoveWindowsFromSpaces, operation, windows, spaces);
    });
}

extern "C" bool skylight_display_space_set(const std::int32_t connection, const CFStringRef display_uuid, const std::uint64_t space_id) noexcept {
    return contain(false, [&] {
        const auto display = (__bridge NSString*)display_uuid;
        const auto operation = [&] { return [[SLSBridgedManagedDisplaySetCurrentSpaceOperation alloc] initWithDisplayIdentifier:[display copy] spaceID:space_id]; };
        return Spaces{.connection = connection}.submit(&SLSManagedDisplaySetCurrentSpace, operation, display, space_id);
    });
}

extern "C" bool skylight_spaces_visibility_set(const std::int32_t connection, const std::uint64_t* const _Nullable CF_NOESCAPE space_ids, const std::size_t count, const bool visible) noexcept {
    return contain(false, [&] {
        NSArray<NSNumber*>* const spaces = boxed(counted(space_ids, count));
        const auto operation = [&] -> NSObject* { return visible ? [[SLSBridgedShowSpacesOperation alloc] initWithSpaces:spaces] : [[SLSBridgedHideSpacesOperation alloc] initWithSpaces:spaces]; };
        return Spaces{.connection = connection}.submit(visible ? &SLSShowSpaces : &SLSHideSpaces, operation, spaces);
    });
}

extern "C" CFArrayRef _Nullable skylight_window_spaces_copy(
    const std::int32_t connection, const CGWindowID* const _Nullable CF_NOESCAPE window_ids, const std::size_t count, const std::uint32_t options, const skylight_space_backend backend) noexcept {
    return contain(nullptr, [&] {
        NSArray<NSNumber*>* const windows = boxed(counted(window_ids, count));
        const auto target = backend == skylight_space_backend_preferred && &SLSCopySpacesForWindows == nullptr && &sls_main_connection_id != nullptr ? sls_main_connection_id() : connection;
        const auto operation = [&] { return [[SLSBridgedCopySpacesForWindowsOperation alloc] initWithOptions:options windows:windows]; };
        return (__bridge_retained CFArrayRef)Spaces{.connection = target, .backend = backend}.query(&SLSCopySpacesForWindows, operation, numbers, options, windows);
    });
}
