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
#include <initializer_list>
#include <optional>
#include <span>
#include <type_traits>
#include <utility>

#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

__attribute__((objc_runtime_visible))
@interface SLSEventAuthenticationMessage : NSObject
+ (nullable instancetype)messageWithEventRecord:(const void*)record pid:(std::int32_t)pid version:(std::uint32_t)version;
@end

__attribute__((objc_runtime_visible))
@interface SLSWindowManagementFallbackBridge : NSObject
- (nullable id)performSynchronousBridgedWindowManagementOperation:(NSObject*)operation;
- (void)performAsynchronousBridgedWindowManagementOperation:(NSObject*)operation;
@end

__attribute__((objc_runtime_visible))
@interface SLSBridgedSpaceCreateOperation : NSObject
- (nullable instancetype)initWithOptions:(std::uint32_t)options values:(nullable NSDictionary*)values;
@end

__attribute__((objc_runtime_visible))
@interface SLSBridgedSpaceDestroyOperation : NSObject
- (nullable instancetype)initWithSpaceID:(std::uint64_t)space_id;
@end

__attribute__((objc_runtime_visible))
@interface SLSBridgedSpaceSetAbsoluteLevelOperation : NSObject
- (nullable instancetype)initWithSpaceID:(std::uint64_t)space_id level:(std::int32_t)level;
@end

__attribute__((objc_runtime_visible))
@interface SLSBridgedSpaceGetAbsoluteLevelOperation : NSObject
- (nullable instancetype)initWithSpaceID:(std::uint64_t)space_id;
@end

__attribute__((objc_runtime_visible))
@interface SLSBridgedSpaceCopyNameOperation : NSObject
- (nullable instancetype)initWithSpaceID:(std::uint64_t)space_id;
@end

__attribute__((objc_runtime_visible))
@interface SLSBridgedSpaceSetNameOperation : NSObject
- (nullable instancetype)initWithSpaceID:(std::uint64_t)space_id name:(NSString*)name;
@end

__attribute__((objc_runtime_visible))
@interface SLSBridgedSpaceAddWindowsAndRemoveFromSpacesOperation : NSObject
- (nullable instancetype)initWithSpaceID:(std::uint64_t)space_id windows:(NSArray<NSNumber*>*)windows options:(std::uint32_t)options;
@end

__attribute__((objc_runtime_visible))
@interface SLSBridgedRemoveWindowsFromSpacesOperation : NSObject
- (nullable instancetype)initWithWindows:(NSArray<NSNumber*>*)windows spaces:(NSArray<NSNumber*>*)spaces;
@end

__attribute__((objc_runtime_visible))
@interface SLSBridgedManagedDisplaySetCurrentSpaceOperation : NSObject
- (nullable instancetype)initWithDisplayIdentifier:(NSString*)display_identifier spaceID:(std::uint64_t)space_id;
@end

__attribute__((objc_runtime_visible))
@interface SLSBridgedShowSpacesOperation : NSObject
- (nullable instancetype)initWithSpaces:(NSArray<NSNumber*>*)spaces;
@end

__attribute__((objc_runtime_visible))
@interface SLSBridgedHideSpacesOperation : NSObject
- (nullable instancetype)initWithSpaces:(NSArray<NSNumber*>*)spaces;
@end

__attribute__((objc_runtime_visible))
@interface SLSBridgedCopySpacesForWindowsOperation : NSObject
- (nullable instancetype)initWithOptions:(std::uint32_t)options windows:(NSArray<NSNumber*>*)windows;
@end

__attribute__((objc_runtime_visible))
@interface SLSBridgedCopySpacesOperation : NSObject
- (nullable instancetype)initWithOptions:(std::uint32_t)options;
@end

__attribute__((objc_runtime_visible))
@interface SLSBridgedCopyWindowsWithOptionsAndTagsOperation : NSObject
- (nullable instancetype)initWithOwner:(std::uint32_t)owner
                                spaces:(NSArray<NSNumber*>*)spaces
                               options:(std::uint32_t)options
                               setTags:(const std::uint64_t*)set_tags
                           clearedTags:(const std::uint64_t*)cleared_tags;
@end

__attribute__((objc_runtime_visible))
@interface SLSBridgedWindowManagementOperationSpaceIDResult : NSObject
- (std::uint64_t)spaceID;
@end

__attribute__((objc_runtime_visible))
@interface SLSBridgedWindowManagementOperationNumbersResult : NSObject
- (nullable NSArray<NSNumber*>*)numbers;
@end

__attribute__((objc_runtime_visible))
@interface SLSBridgedWindowManagementOperationInt32Result : NSObject
- (std::int32_t)int32Value;
@end

__attribute__((objc_runtime_visible))
@interface SLSBridgedWindowManagementOperationStringResult : NSObject
- (nullable NSString*)string;
@end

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

constexpr std::uint32_t all_spaces = 0x7;

[[gnu::cold]] auto failed(id cause, auto fallback) noexcept {
    os_log_fault(OS_LOG_DEFAULT, "%{public}@", cause);
    return fallback;
}

template <std::invocable Operation>
auto contain(const std::invoke_result_t<Operation> fallback, Operation&& operation) noexcept -> std::invoke_result_t<Operation> {
    @autoreleasepool {
        try {
            @try {
                return std::invoke(std::forward<Operation>(operation));
            } @catch (id exception) {
                return failed(exception, fallback);
            }
        } catch (const std::exception& exception) {
            return failed(@(exception.what()), fallback);
        } catch (...) {
            return failed(@"Unknown exception", fallback);
        }
    }
}

template <typename Number>
auto boxed(const std::span<const Number> items) -> NSArray<NSNumber*>* {
    NSMutableArray<NSNumber*>* const array = [NSMutableArray arrayWithCapacity:items.size()];
    std::ranges::for_each(items, [array](const Number value) { [array addObject:@(value)]; });
    return array;
}

auto main_bridge() -> SLSWindowManagementFallbackBridge* {
    [[clang::no_destroy]] static SLSWindowManagementFallbackBridge* const target = [SLSWindowManagementFallbackBridge new];
    return target;
}

template <typename Result>
auto with_bridge(const std::int32_t connection, const Result fallback, auto operation) -> Result {
    SLSWindowManagementFallbackBridge* const target = &SLSMainConnectionID != nullptr && connection == SLSMainConnectionID() ? main_bridge() : nil;
    const auto invoke = [&] {
        @synchronized(target) {
            return operation(target);
        }
    };
    return target == nil ? fallback : invoke();
}

auto submitted(const std::int32_t connection, const Class operation_class, SEL const initializer, std::invocable auto make_operation) -> bool {
    return with_bridge(connection, false, [&](SLSWindowManagementFallbackBridge* bridge) {
        NSObject* const operation =
            [bridge respondsToSelector:@selector(performAsynchronousBridgedWindowManagementOperation:)] && [operation_class instancesRespondToSelector:initializer] ? make_operation() : nil;
        return operation != nil && ([bridge performAsynchronousBridgedWindowManagementOperation:operation], true);
    });
}

auto requested(const std::int32_t connection, const Class operation_class, SEL const initializer, std::invocable auto make_operation) -> id _Nullable {
    return with_bridge<id>(connection, nil, [&](SLSWindowManagementFallbackBridge* bridge) {
        NSObject* const operation =
            [bridge respondsToSelector:@selector(performSynchronousBridgedWindowManagementOperation:)] && [operation_class instancesRespondToSelector:initializer] ? make_operation() : nil;
        return operation == nil ? nil : [bridge performSynchronousBridgedWindowManagementOperation:operation];
    });
}

template <auto* Direct>
auto is_bridged(const skylight_space_backend backend) noexcept -> bool {
    return backend == skylight_space_backend_fallback || (backend == skylight_space_backend_preferred && Direct == nullptr);
}

template <auto* Direct>
auto routed(const skylight_space_backend backend, const Class operation, SEL const initializer, std::invocable auto bridged, const std::int32_t connection, const auto... arguments) -> bool {
    return is_bridged<Direct>(backend) ? submitted(connection, operation, initializer, bridged) : Direct != nullptr && (Direct(connection, arguments...), true);
}

auto numbers(id result) -> NSArray<NSNumber*>* _Nullable {
    return [result respondsToSelector:@selector(numbers)] ? [static_cast<SLSBridgedWindowManagementOperationNumbersResult*>(result) numbers] : nil;
}

auto space_exists(const std::int32_t connection, const std::uint64_t space, const bool bridged) -> std::optional<bool> {
    const auto inventory = [&] {
        return numbers(requested(connection, SLSBridgedCopySpacesOperation.class, @selector(initWithOptions:), [] { return [[SLSBridgedCopySpacesOperation alloc] initWithOptions:all_spaces]; }));
    };
    NSArray<NSNumber*>* const spaces = bridged ? inventory() : (&SLSCopySpaces != nullptr ? SLSCopySpaces(connection, all_spaces) : nil);
    const bool found = [spaces containsObject:@(space)];
    return spaces == nil ? std::nullopt : std::optional{found};
}

auto space_level(const skylight_unmanaged_space& space) -> std::optional<std::int32_t> {
    const auto bridged = [&] -> std::optional<std::int32_t> {
        const id result = requested(space.connection, SLSBridgedSpaceGetAbsoluteLevelOperation.class, @selector(initWithSpaceID:), [&] {
            return [[SLSBridgedSpaceGetAbsoluteLevelOperation alloc] initWithSpaceID:space.space_id];
        });
        return [result respondsToSelector:@selector(int32Value)] ? std::optional{[static_cast<SLSBridgedWindowManagementOperationInt32Result*>(result) int32Value]} : std::nullopt;
    };
    return space.bridged ? bridged() : (&SLSSpaceGetAbsoluteLevel != nullptr ? std::optional{SLSSpaceGetAbsoluteLevel(space.connection, space.space_id)} : std::nullopt);
}

auto space_name(const std::int32_t connection, const std::uint64_t space_id, const skylight_space_backend backend) -> NSString* _Nullable {
    const auto bridged = [&] {
        const id result =
            requested(connection, SLSBridgedSpaceCopyNameOperation.class, @selector(initWithSpaceID:), [&] { return [[SLSBridgedSpaceCopyNameOperation alloc] initWithSpaceID:space_id]; });
        return [result respondsToSelector:@selector(string)] ? [static_cast<SLSBridgedWindowManagementOperationStringResult*>(result) string] : nil;
    };
    return is_bridged<&SLSSpaceCopyName>(backend) ? bridged() : (&SLSSpaceCopyName != nullptr ? SLSSpaceCopyName(connection, space_id) : nil);
}

auto destroy_space(const skylight_unmanaged_space& space) -> CGError {
    const auto exists = [&] { return space_exists(space.connection, space.space_id, space.bridged); };
    const auto submit = [&] {
        return routed<&SLSSpaceDestroy>(
            space.bridged ? skylight_space_backend_fallback : skylight_space_backend_native,
            SLSBridgedSpaceDestroyOperation.class,
            @selector(initWithSpaceID:),
            [&] { return [[SLSBridgedSpaceDestroyOperation alloc] initWithSpaceID:space.space_id]; },
            space.connection,
            space.space_id);
    };
    return space.space_id == 0 || exists() == false ? kCGErrorSuccess : !submit() ? kCGErrorNotImplemented : exists() == false ? kCGErrorSuccess : kCGErrorCannotComplete;
}

struct Pending_space {
    skylight_unmanaged_space space;

    explicit Pending_space(const skylight_unmanaged_space created)
        : space{created} {}

    Pending_space(const Pending_space&) = delete;
    auto operator=(const Pending_space&) -> Pending_space& = delete;
    Pending_space(Pending_space&&) = delete;
    auto operator=(Pending_space&&) -> Pending_space& = delete;

    ~Pending_space() noexcept {
        const auto status = space.space_id == 0 ? kCGErrorSuccess : contain(kCGErrorFailure, [this] { return destroy_space(space); });
        os_log_fault(status == kCGErrorSuccess ? OS_LOG_DISABLED : OS_LOG_DEFAULT, "Could not destroy space %llu (%d)", space.space_id, status);
    }
};

auto space_backend(const std::int32_t connection, const bool needs_recovery) -> std::optional<skylight_space_backend> {
    const bool native = &SLSSpaceCreate != nullptr && &SLSSpaceSetAbsoluteLevel != nullptr && &SLSSpaceGetAbsoluteLevel != nullptr && &SLSSpaceDestroy != nullptr && &SLSCopySpaces != nullptr
                        && &SLSSpaceAddWindowsAndRemoveFromSpaces != nullptr && &SLSCopySpacesForWindows != nullptr
                        && (!needs_recovery || (&SLSRemoveWindowsFromSpaces != nullptr && &SLSSpaceCopyName != nullptr && &SLSSpaceSetName != nullptr && &SLSCopyWindowsWithOptionsAndTags != nullptr));
    const auto fallback = [needs_recovery](SLSWindowManagementFallbackBridge* bridge) -> std::optional<skylight_space_backend> {
        const auto supports = [](const std::initializer_list<std::pair<Class, SEL>> methods) {
            return std::ranges::all_of(methods, [](const auto& method) { return [method.first instancesRespondToSelector:method.second]; });
        };
        const bool available = [bridge respondsToSelector:@selector(performSynchronousBridgedWindowManagementOperation:)] &&
                               [bridge respondsToSelector:@selector(performAsynchronousBridgedWindowManagementOperation:)]
                               && supports({
                                   {SLSBridgedSpaceCreateOperation.class, @selector(initWithOptions:values:)},
                                   {SLSBridgedSpaceDestroyOperation.class, @selector(initWithSpaceID:)},
                                   {SLSBridgedSpaceSetAbsoluteLevelOperation.class, @selector(initWithSpaceID:level:)},
                                   {SLSBridgedSpaceGetAbsoluteLevelOperation.class, @selector(initWithSpaceID:)},
                                   {SLSBridgedCopySpacesOperation.class, @selector(initWithOptions:)},
                                   {SLSBridgedSpaceAddWindowsAndRemoveFromSpacesOperation.class, @selector(initWithSpaceID:windows:options:)},
                                   {SLSBridgedCopySpacesForWindowsOperation.class, @selector(initWithOptions:windows:)},
                               })
                               && (!needs_recovery
                                   || supports({
                                       {SLSBridgedRemoveWindowsFromSpacesOperation.class, @selector(initWithWindows:spaces:)},
                                       {SLSBridgedSpaceCopyNameOperation.class, @selector(initWithSpaceID:)},
                                       {SLSBridgedSpaceSetNameOperation.class, @selector(initWithSpaceID:name:)},
                                       {SLSBridgedCopyWindowsWithOptionsAndTagsOperation.class, @selector(initWithOwner:spaces:options:setTags:clearedTags:)},
                                   }));
        return available ? std::optional{skylight_space_backend_fallback} : std::nullopt;
    };
    return connection <= 0 ? std::nullopt : native ? std::optional{skylight_space_backend_native} : with_bridge<std::optional<skylight_space_backend>>(connection, std::nullopt, fallback);
}

auto create_space(const std::int32_t connection,
    const std::uint32_t options,
    const std::int32_t level,
    const skylight_space_backend backend,
    NSString* const _Nullable recovery_name,
    skylight_unmanaged_space& out_space) -> CGError {
    const bool native = backend == skylight_space_backend_native;
    const auto bridged = [&] {
        const id result = requested(
            connection, SLSBridgedSpaceCreateOperation.class, @selector(initWithOptions:values:), [&] { return [[SLSBridgedSpaceCreateOperation alloc] initWithOptions:options values:nil]; });
        return [result respondsToSelector:@selector(spaceID)] ? [static_cast<SLSBridgedWindowManagementOperationSpaceIDResult*>(result) spaceID] : std::uint64_t{0};
    };
    const auto space_id = native ? SLSSpaceCreate(connection, options, nil) : bridged();
    Pending_space pending{{.space_id = space_id, .connection = connection, .bridged = !native}};
    const auto raise = [&] {
        return routed<&SLSSpaceSetAbsoluteLevel>(
            backend,
            SLSBridgedSpaceSetAbsoluteLevelOperation.class,
            @selector(initWithSpaceID:level:),
            [&] { return [[SLSBridgedSpaceSetAbsoluteLevelOperation alloc] initWithSpaceID:space_id level:level]; },
            connection,
            space_id,
            level);
    };
    const auto name = [&] {
        return recovery_name == nil
               || (routed<&SLSSpaceSetName>(
                       backend,
                       SLSBridgedSpaceSetNameOperation.class,
                       @selector(initWithSpaceID:name:),
                       [&] { return [[SLSBridgedSpaceSetNameOperation alloc] initWithSpaceID:space_id name:recovery_name]; },
                       connection,
                       space_id,
                       recovery_name)
                   && [space_name(connection, space_id, backend) isEqualToString:recovery_name]);
    };
    const bool verified = space_id != 0 && raise() && space_exists(connection, space_id, !native) == true && space_level(pending.space) == level && name();
    return verified ? (out_space = std::exchange(pending.space, {}), kCGErrorSuccess) : kCGErrorCannotComplete;
}

}

// --- [EVENTS]

extern "C" bool skylight_event_authenticate(const CGEventRef event, const std::int32_t pid, const std::uint32_t version) noexcept {
    const auto held = [](auto* const pointer) static { return pointer != nullptr ? std::optional{pointer} : std::nullopt; };
    return contain(false, [&] {
        const bool present =
            &SLEventRecordPointer != nullptr && &SLEventSetAuthenticationMessage != nullptr && [SLSEventAuthenticationMessage respondsToSelector:@selector(messageWithEventRecord:pid:version:)];
        return held(present ? SLEventRecordPointer(event) : nullptr)
            .and_then([&](const void* const record) { return held([SLSEventAuthenticationMessage messageWithEventRecord:record pid:pid version:version]); })
            .transform([event](SLSEventAuthenticationMessage* const message) {
                SLEventSetAuthenticationMessage(event, message);
                return true;
            })
            .value_or(false);
    });
}

// --- [SPACES]

extern "C" bool skylight_unmanaged_space_is_available(const std::int32_t connection) noexcept {
    return contain(false, [&] { return space_backend(connection, false).has_value(); });
}

extern "C" CGError skylight_unmanaged_space_create(
    const std::int32_t connection, const std::uint32_t options, const std::int32_t level, const CFStringRef _Nullable recovery_name, skylight_unmanaged_space* const out_space) noexcept {
    return contain(kCGErrorFailure, [&] {
        return out_space->space_id != 0 || connection <= 0
                   ? kCGErrorIllegalArgument
                   : space_backend(connection, recovery_name != nullptr)
                         .transform([&](const skylight_space_backend backend) { return create_space(connection, options, level, backend, (__bridge NSString*)recovery_name, *out_space); })
                         .value_or(kCGErrorNotImplemented);
    });
}

extern "C" void skylight_unmanaged_space_destroy(const skylight_unmanaged_space space) noexcept { const Pending_space pending{space}; }

extern "C" CGError skylight_park_space_destroy(const std::int32_t connection, const std::uint64_t space_id, const skylight_space_backend backend, const CFStringRef recovery_name) noexcept {
    const auto destroy = [&] {
        const bool bridged = backend == skylight_space_backend_fallback;
        const auto empty = [&] {
            constexpr std::uint32_t owner = 0;
            constexpr std::uint32_t all_windows = 0x7;
            std::uint64_t set_tags = 0;
            std::uint64_t clear_tags = 0;
            NSArray<NSNumber*>* const spaces = @[ @(space_id) ];
            const auto make_operation = [&] {
                return [[SLSBridgedCopyWindowsWithOptionsAndTagsOperation alloc] initWithOwner:owner spaces:spaces options:all_windows setTags:&set_tags clearedTags:&clear_tags];
            };
            NSArray<NSNumber*>* const windows =
                bridged ? numbers(requested(connection, SLSBridgedCopyWindowsWithOptionsAndTagsOperation.class, @selector(initWithOwner:spaces:options:setTags:clearedTags:), make_operation))
                : &SLSCopyWindowsWithOptionsAndTags != nullptr ? SLSCopyWindowsWithOptionsAndTags(connection, owner, spaces, all_windows, &set_tags, &clear_tags)
                                                               : nil;
            return windows != nil && windows.count == 0;
        };
        return space_exists(connection, space_id, bridged)
            .transform([&](const bool exists) {
                return !exists ? kCGErrorSuccess
                       : [space_name(connection, space_id, backend) isEqualToString:(__bridge NSString*)recovery_name] && empty()
                           ? destroy_space({.space_id = space_id, .connection = connection, .bridged = bridged})
                           : kCGErrorCannotComplete;
            })
            .value_or(kCGErrorCannotComplete);
    };
    return connection <= 0 || space_id == 0 || backend == skylight_space_backend_preferred ? kCGErrorIllegalArgument : contain(kCGErrorFailure, destroy);
}

extern "C" CFStringRef _Nullable skylight_space_name_copy(const std::int32_t connection, const std::uint64_t space_id, const skylight_space_backend backend) noexcept {
    return contain(static_cast<CFStringRef>(nullptr), [&] { return static_cast<CFStringRef>(CFBridgingRetain(space_name(connection, space_id, backend))); });
}

extern "C" CGError skylight_space_exists(const std::int32_t connection, const std::uint64_t space_id, const skylight_space_backend backend, bool* const out_exists) noexcept {
    return contain(kCGErrorFailure, [&] {
        const auto exists = space_exists(connection, space_id, is_bridged<&SLSCopySpaces>(backend));
        return exists.has_value() ? (*out_exists = *exists, kCGErrorSuccess) : kCGErrorCannotComplete;
    });
}

extern "C" bool skylight_space_add_windows(const std::int32_t connection,
    const std::uint64_t space_id,
    const std::uint32_t* const CF_NOESCAPE window_ids,
    const std::size_t count,
    const std::uint32_t options,
    const skylight_space_backend backend) noexcept {
    return contain(false, [&] {
        NSArray<NSNumber*>* const windows = boxed(std::span{window_ids, count});
        return routed<&SLSSpaceAddWindowsAndRemoveFromSpaces>(
            backend,
            SLSBridgedSpaceAddWindowsAndRemoveFromSpacesOperation.class,
            @selector(initWithSpaceID:windows:options:),
            [&] { return [[SLSBridgedSpaceAddWindowsAndRemoveFromSpacesOperation alloc] initWithSpaceID:space_id windows:windows options:options]; },
            connection,
            space_id,
            windows,
            options);
    });
}

extern "C" bool skylight_spaces_remove_windows(const std::int32_t connection,
    const std::uint32_t* const CF_NOESCAPE window_ids,
    const std::size_t window_count,
    const std::uint64_t* const CF_NOESCAPE space_ids,
    const std::size_t space_count,
    const skylight_space_backend backend) noexcept {
    return contain(false, [&] {
        NSArray<NSNumber*>* const windows = boxed(std::span{window_ids, window_count});
        NSArray<NSNumber*>* const spaces = boxed(std::span{space_ids, space_count});
        return routed<&SLSRemoveWindowsFromSpaces>(
            backend,
            SLSBridgedRemoveWindowsFromSpacesOperation.class,
            @selector(initWithWindows:spaces:),
            [&] { return [[SLSBridgedRemoveWindowsFromSpacesOperation alloc] initWithWindows:windows spaces:spaces]; },
            connection,
            windows,
            spaces);
    });
}

extern "C" bool skylight_display_space_set(const std::int32_t connection, const CFStringRef display_uuid, const std::uint64_t space_id) noexcept {
    return contain(false, [&] {
        const auto display = (__bridge NSString*)display_uuid;
        return routed<&SLSManagedDisplaySetCurrentSpace>(
            skylight_space_backend_preferred,
            SLSBridgedManagedDisplaySetCurrentSpaceOperation.class,
            @selector(initWithDisplayIdentifier:spaceID:),
            [&] { return [[SLSBridgedManagedDisplaySetCurrentSpaceOperation alloc] initWithDisplayIdentifier:display spaceID:space_id]; },
            connection,
            display,
            space_id);
    });
}

extern "C" bool skylight_spaces_visibility_set(const std::int32_t connection, const std::uint64_t* const CF_NOESCAPE space_ids, const std::size_t count, const bool visible) noexcept {
    return contain(false, [&] {
        NSArray<NSNumber*>* const spaces = boxed(std::span{space_ids, count});
        return visible ? routed<&SLSShowSpaces>(
                             skylight_space_backend_preferred,
                             SLSBridgedShowSpacesOperation.class,
                             @selector(initWithSpaces:),
                             [&] { return [[SLSBridgedShowSpacesOperation alloc] initWithSpaces:spaces]; },
                             connection,
                             spaces)
                       : routed<&SLSHideSpaces>(
                             skylight_space_backend_preferred,
                             SLSBridgedHideSpacesOperation.class,
                             @selector(initWithSpaces:),
                             [&] { return [[SLSBridgedHideSpacesOperation alloc] initWithSpaces:spaces]; },
                             connection,
                             spaces);
    });
}

extern "C" CFArrayRef _Nullable skylight_window_spaces_copy(
    const std::int32_t connection, const std::uint32_t* const CF_NOESCAPE window_ids, const std::size_t count, const std::uint32_t options, const skylight_space_backend backend) noexcept {
    return contain(nullptr, [&] {
        NSArray<NSNumber*>* const windows = boxed(std::span{window_ids, count});
        const auto bridged = [&] {
            const auto bridge_connection = backend == skylight_space_backend_preferred && &SLSMainConnectionID != nullptr ? SLSMainConnectionID() : connection;
            return numbers(requested(bridge_connection, SLSBridgedCopySpacesForWindowsOperation.class, @selector(initWithOptions:windows:), [&] {
                return [[SLSBridgedCopySpacesForWindowsOperation alloc] initWithOptions:options windows:windows];
            }));
        };
        const bool use_fallback = backend == skylight_space_backend_fallback || (backend == skylight_space_backend_preferred && &SLSCopySpacesForWindows == nullptr);
        return (__bridge_retained CFArrayRef)(use_fallback ? bridged() : (&SLSCopySpacesForWindows != nullptr ? SLSCopySpacesForWindows(connection, options, windows) : nil));
    });
}
