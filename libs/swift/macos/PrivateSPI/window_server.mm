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
#include <optional>
#include <span>
#include <type_traits>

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
- (void)performWindowManagementBridgeTransactionUsingBlock:(void (^)())block;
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
@interface SLSBridgedSpaceAddWindowsAndRemoveFromSpacesOperation : NSObject
- (nullable instancetype)initWithSpaceID:(std::uint64_t)space_id windows:(NSArray<NSNumber*>*)windows options:(std::uint32_t)options;
@end

__attribute__((objc_runtime_visible))
@interface SLSBridgedMoveWindowsToManagedSpaceOperation : NSObject
- (nullable instancetype)initWithWindows:(NSArray<NSNumber*>*)windows spaceID:(std::uint64_t)space_id;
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
@interface SLSBridgedWindowManagementOperationSpaceIDResult : NSObject
- (std::uint64_t)spaceID;
@end

__attribute__((objc_runtime_visible))
@interface SLSBridgedWindowManagementOperationNumbersResult : NSObject
- (nullable NSArray<NSNumber*>*)numbers;
@end

// --- [OPERATIONS] ----------------------------------------------------------------------

extern "C" {
[[clang::weak_import, gnu::nothrow]] void SLEventSetAuthenticationMessage(CGEventRef event, SLSEventAuthenticationMessage* message);
[[clang::weak_import, gnu::nothrow]] std::uint64_t SLSSpaceCreate(std::int32_t connection, std::uint32_t options, NSDictionary* _Nullable values);
[[clang::weak_import, gnu::nothrow]] CGError SLSSpaceDestroy(std::int32_t connection, std::uint64_t space);
[[clang::weak_import, gnu::nothrow]] CGError SLSSpaceSetAbsoluteLevel(std::int32_t connection, std::uint64_t space, std::int32_t level);
[[clang::weak_import, gnu::nothrow]] std::int32_t SLSSpaceGetAbsoluteLevel(std::int32_t connection, std::uint64_t space);
[[clang::weak_import, gnu::nothrow]] void SLSSpaceAddWindowsAndRemoveFromSpaces(std::int32_t connection, std::uint64_t space, NSArray<NSNumber*>* windows, std::uint32_t options);
[[clang::weak_import, gnu::nothrow]] void SLSMoveWindowsToManagedSpace(std::int32_t connection, NSArray<NSNumber*>* windows, std::uint64_t space);
[[clang::weak_import, gnu::nothrow]] void SLSRemoveWindowsFromSpaces(std::int32_t connection, NSArray<NSNumber*>* windows, NSArray<NSNumber*>* spaces);
[[clang::weak_import, gnu::nothrow]] void SLSManagedDisplaySetCurrentSpace(std::int32_t connection, NSString* display, std::uint64_t space);
[[clang::weak_import, gnu::nothrow]] void SLSShowSpaces(std::int32_t connection, NSArray<NSNumber*>* spaces);
[[clang::weak_import, gnu::nothrow]] void SLSHideSpaces(std::int32_t connection, NSArray<NSNumber*>* spaces);
[[clang::weak_import, gnu::nothrow]] NSArray<NSNumber*>* _Nullable SLSCopySpacesForWindows(std::int32_t connection, std::uint32_t options, NSArray<NSNumber*>* windows) NS_RETURNS_RETAINED;
}

namespace {

template <std::invocable Operation>
auto contain(const std::invoke_result_t<Operation> fallback, Operation operation) noexcept -> std::invoke_result_t<Operation> try {
    @autoreleasepool {
        return operation();
    }
} catch (id exception) {
    os_log_fault(OS_LOG_DEFAULT, "%{public}@", exception);
    return fallback;
} catch (const std::exception& exception) {
    os_log_fault(OS_LOG_DEFAULT, "%{public}s", exception.what());
    return fallback;
} catch (...) {
    os_log_fault(OS_LOG_DEFAULT, "unknown exception");
    return fallback;
}

template <typename Number>
auto boxed(const Number* const _Nullable items, const std::size_t count) -> NSArray<NSNumber*>* {
    NSMutableArray<NSNumber*>* const array = [NSMutableArray arrayWithCapacity:count];
    std::ranges::for_each(std::span{items, count}, [array](const Number value) { [array addObject:@(value)]; });
    return array;
}

auto bridge() -> SLSWindowManagementFallbackBridge* _Nullable {
    static SLSWindowManagementFallbackBridge* const held = [SLSWindowManagementFallbackBridge new];
    return held;
}

auto submitted(NSObject* const _Nullable operation) -> bool {
    SLSWindowManagementFallbackBridge* const held = operation == nil ? nil : bridge();
    [held performWindowManagementBridgeTransactionUsingBlock:^{
        [held performAsynchronousBridgedWindowManagementOperation:operation];
    }];
    return held != nil;
}

template <typename Result>
auto requested(NSObject* const _Nullable operation) -> Result* _Nullable {
    return operation == nil ? nil : [bridge() performSynchronousBridgedWindowManagementOperation:operation];
}

template <auto* Direct>
auto routed(std::invocable auto bridged, const auto... arguments) -> bool {
    return Direct == nullptr ? submitted(bridged()) : (Direct(arguments...), true);
}

auto direct() -> bool { return &SLSSpaceCreate != nullptr && &SLSSpaceSetAbsoluteLevel != nullptr && &SLSSpaceDestroy != nullptr; }

}

// --- [EVENTS]

extern "C" bool rasm_sls_event_authenticate(const CGEventRef event, const std::int32_t pid, const std::uint32_t version) noexcept {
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

extern "C" bool rasm_sls_spaces_available_check() noexcept {
    return contain(false, [] {
        return direct()
               || ([SLSWindowManagementFallbackBridge class] != Nil && [SLSBridgedSpaceCreateOperation class] != Nil && [SLSBridgedSpaceDestroyOperation class] != Nil &&
                   [SLSBridgedSpaceSetAbsoluteLevelOperation class] != Nil);
    });
}

extern "C" CGError rasm_sls_unmanaged_space_create(const std::int32_t connection, const std::uint32_t options, const std::int32_t level, rasm_sls_unmanaged_space* const out_space) noexcept {
    return contain(kCGErrorNotImplemented, [&] {
        const bool route = direct();
        const std::uint64_t space = route ? SLSSpaceCreate(connection, options, nil)
                                          : [requested<SLSBridgedWindowManagementOperationSpaceIDResult>([[SLSBridgedSpaceCreateOperation alloc] initWithOptions:options values:nil]) spaceID];
        const auto raised = [&] {
            const CGError status = SLSSpaceSetAbsoluteLevel(connection, space, level);
            return status == kCGErrorSuccess && &SLSSpaceGetAbsoluteLevel != nullptr && SLSSpaceGetAbsoluteLevel(connection, space) != level ? kCGErrorFailure : status;
        };
        const auto bridged = [&] { return submitted([[SLSBridgedSpaceSetAbsoluteLevelOperation alloc] initWithSpaceID:space level:level]) ? kCGErrorSuccess : kCGErrorNotImplemented; };
        const CGError status = space == 0 ? (route ? kCGErrorFailure : kCGErrorNotImplemented) : route ? raised() : bridged();
        const bool made = status == kCGErrorSuccess;
        *out_space = {.space_id = made ? space : 0, .connection = connection};
        rasm_sls_space_destroy(connection, made ? 0 : space);
        return status;
    });
}

extern "C" void rasm_sls_unmanaged_space_destroy(const rasm_sls_unmanaged_space space) noexcept { rasm_sls_space_destroy(space.connection, space.space_id); }

extern "C" CGError rasm_sls_space_destroy(const std::int32_t connection, const std::uint64_t space_id) noexcept {
    return contain(kCGErrorNotImplemented, [&] {
        const CGError status = space_id == 0 ? kCGErrorIllegalArgument : &SLSSpaceDestroy != nullptr ? SLSSpaceDestroy(connection, space_id) : kCGErrorNotImplemented;
        return status == kCGErrorSuccess || space_id == 0 || !submitted([[SLSBridgedSpaceDestroyOperation alloc] initWithSpaceID:space_id]) ? status : kCGErrorSuccess;
    });
}

extern "C" bool rasm_sls_space_windows_add_and_remove(
    const std::int32_t connection, const std::uint64_t space_id, const std::uint32_t* const CF_NOESCAPE window_ids, const std::size_t count, const std::uint32_t options) noexcept {
    return contain(false, [&] {
        NSArray<NSNumber*>* const windows = boxed(window_ids, count);
        return routed<&SLSSpaceAddWindowsAndRemoveFromSpaces>(
            [&] { return [[SLSBridgedSpaceAddWindowsAndRemoveFromSpacesOperation alloc] initWithSpaceID:space_id windows:windows options:options]; }, connection, space_id, windows, options);
    });
}

extern "C" bool rasm_sls_space_windows_move(const std::int32_t connection, const std::uint32_t* const CF_NOESCAPE window_ids, const std::size_t count, const std::uint64_t space_id) noexcept {
    return contain(false, [&] {
        NSArray<NSNumber*>* const windows = boxed(window_ids, count);
        return routed<&SLSMoveWindowsToManagedSpace>([&] { return [[SLSBridgedMoveWindowsToManagedSpaceOperation alloc] initWithWindows:windows spaceID:space_id]; }, connection, windows, space_id);
    });
}

extern "C" bool rasm_sls_space_windows_remove(const std::int32_t connection,
                                              const std::uint32_t* const CF_NOESCAPE window_ids,
                                              const std::size_t count,
                                              const std::uint64_t* const CF_NOESCAPE space_ids,
                                              const std::size_t space_count) noexcept {
    return contain(false, [&] {
        NSArray<NSNumber*>* const windows = boxed(window_ids, count);
        NSArray<NSNumber*>* const spaces = boxed(space_ids, space_count);
        return routed<&SLSRemoveWindowsFromSpaces>([&] { return [[SLSBridgedRemoveWindowsFromSpacesOperation alloc] initWithWindows:windows spaces:spaces]; }, connection, windows, spaces);
    });
}

extern "C" bool rasm_sls_managed_display_space_set(const std::int32_t connection, const CFStringRef display_uuid, const std::uint64_t space_id) noexcept {
    return contain(false, [&] {
        NSString* const display = (__bridge NSString*)display_uuid;
        return routed<&SLSManagedDisplaySetCurrentSpace>(
            [&] { return [[SLSBridgedManagedDisplaySetCurrentSpaceOperation alloc] initWithDisplayIdentifier:display spaceID:space_id]; }, connection, display, space_id);
    });
}

extern "C" bool rasm_sls_spaces_visibility_set(const std::int32_t connection, const std::uint64_t* const CF_NOESCAPE space_ids, const std::size_t count, const bool visible) noexcept {
    return contain(false, [&] {
        NSArray<NSNumber*>* const spaces = boxed(space_ids, count);
        return visible ? routed<&SLSShowSpaces>([&] { return [[SLSBridgedShowSpacesOperation alloc] initWithSpaces:spaces]; }, connection, spaces)
                       : routed<&SLSHideSpaces>([&] { return [[SLSBridgedHideSpacesOperation alloc] initWithSpaces:spaces]; }, connection, spaces);
    });
}

extern "C" CFArrayRef _Nullable rasm_sls_window_spaces_copy(const std::int32_t connection,
                                                            const std::uint32_t* const CF_NOESCAPE window_ids,
                                                            const std::size_t count,
                                                            const std::uint32_t options) noexcept {
    return contain(nullptr, [&] {
        NSArray<NSNumber*>* const windows = boxed(window_ids, count);
        return (__bridge_retained CFArrayRef)(&SLSCopySpacesForWindows != nullptr
                                                  ? SLSCopySpacesForWindows(connection, options, windows)
                                                  : [requested<SLSBridgedWindowManagementOperationNumbersResult>([[SLSBridgedCopySpacesForWindowsOperation alloc] initWithOptions:options
                                                                                                                                                                          windows:windows]) numbers]);
    });
}
