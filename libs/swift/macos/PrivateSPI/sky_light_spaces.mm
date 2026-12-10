#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include "sky_light_spaces.h"

#include <CoreFoundation/CFArray.h>
#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFDictionary.h>
#include <CoreGraphics/CGError.h>
#import <Foundation/NSArray.h>
#import <Foundation/NSDictionary.h>
#import <Foundation/NSObject.h>
#import <Foundation/NSString.h>
#import <Foundation/NSValue.h>
#include <dispatch/dispatch.h>

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <span>
#include <type_traits>
#include <utility>

#include "boundary.hpp"

// --- [TYPES] ---------------------------------------------------------------------------

__attribute__((objc_runtime_visible))
@interface SLSWindowManagementFallbackBridge : NSObject
- (nullable NSObject*)performSynchronousBridgedWindowManagementOperation:(NSObject*)operation;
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
@property (readonly) std::uint64_t spaceID;
@end

__attribute__((objc_runtime_visible))
@interface SLSBridgedWindowManagementOperationNumbersResult : NSObject
@property (readonly, nullable) NSArray<NSNumber*>* numbers;
@end

// --- [CONSTANTS] -----------------------------------------------------------------------

namespace {

constexpr std::uint32_t k_space_flag_bridge{1U};

static_assert(sizeof(rasm_sls_unmanaged_space) == 16U);
static_assert(alignof(rasm_sls_unmanaged_space) == 8U);
static_assert(offsetof(rasm_sls_unmanaged_space, space_id) == 0U);
static_assert(offsetof(rasm_sls_unmanaged_space, connection) == 8U);
static_assert(offsetof(rasm_sls_unmanaged_space, flags) == 12U);

}

// --- [SERVICES] ------------------------------------------------------------------------

namespace {

class Fallback_bridge {
public:
    static auto shared() -> SLSWindowManagementFallbackBridge* _Nullable {
        dispatch_once(&once_token, ^{
            const Class bridge_cls = [SLSWindowManagementFallbackBridge class];
            if (bridge_cls != Nil) {
                raw_instance = (__bridge_retained CFTypeRef)[[SLSWindowManagementFallbackBridge alloc] init];
            }
        });
        return (__bridge SLSWindowManagementFallbackBridge*)raw_instance;
    }

    static auto available() -> bool {
        const Class bridge = [SLSWindowManagementFallbackBridge class];
        return bridge != Nil && [bridge instancesRespondToSelector:@selector(performSynchronousBridgedWindowManagementOperation:)] &&
               [bridge instancesRespondToSelector:@selector(performAsynchronousBridgedWindowManagementOperation:)] && [SLSBridgedSpaceCreateOperation class] != Nil &&
               [SLSBridgedSpaceDestroyOperation class] != Nil && [SLSBridgedSpaceSetAbsoluteLevelOperation class] != Nil && [SLSBridgedSpaceAddWindowsAndRemoveFromSpacesOperation class] != Nil &&
               [SLSBridgedMoveWindowsToManagedSpaceOperation class] != Nil && [SLSBridgedRemoveWindowsFromSpacesOperation class] != Nil && [SLSBridgedCopySpacesForWindowsOperation class] != Nil;
    }

private:
    static inline constinit dispatch_once_t once_token{};
    static inline constinit CFTypeRef _Nullable raw_instance{nullptr};
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

extern "C" {

[[gnu::nothrow]] std::uint64_t rasm_raw_sls_space_create(std::int32_t connection, std::int32_t flags, CFDictionaryRef _Nullable values) __asm__("_SLSSpaceCreate") __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_sls_space_destroy(std::int32_t connection, std::uint64_t space_id) __asm__("_SLSSpaceDestroy") __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_sls_space_set_absolute_level(std::int32_t connection, std::uint64_t space_id, std::int32_t level) __asm__("_SLSSpaceSetAbsoluteLevel")
    __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_sls_space_get_absolute_level(std::int32_t connection, std::uint64_t space_id) __asm__("_SLSSpaceGetAbsoluteLevel") __attribute__((weak_import));
[[gnu::nothrow]] void
rasm_raw_sls_space_add_windows_and_remove_from_spaces(std::int32_t connection, std::uint64_t space_id, CFArrayRef windows, std::uint32_t options) __asm__("_SLSSpaceAddWindowsAndRemoveFromSpaces")
    __attribute__((weak_import));
[[gnu::nothrow]] void rasm_raw_sls_move_windows_to_managed_space(std::int32_t connection, CFArrayRef windows, std::uint64_t space_id) __asm__("_SLSMoveWindowsToManagedSpace")
    __attribute__((weak_import));
[[gnu::nothrow]] void rasm_raw_sls_remove_windows_from_spaces(std::int32_t connection, CFArrayRef windows, CFArrayRef spaces) __asm__("_SLSRemoveWindowsFromSpaces") __attribute__((weak_import));
[[gnu::nothrow]] void rasm_raw_sls_managed_display_set_current_space(std::int32_t connection, CFStringRef display_uuid, std::uint64_t space_id) __asm__("_SLSManagedDisplaySetCurrentSpace")
    __attribute__((weak_import));
[[gnu::nothrow]] void rasm_raw_sls_show_spaces(std::int32_t connection, CFArrayRef spaces) __asm__("_SLSShowSpaces") __attribute__((weak_import));
[[gnu::nothrow]] void rasm_raw_sls_hide_spaces(std::int32_t connection, CFArrayRef spaces) __asm__("_SLSHideSpaces") __attribute__((weak_import));
[[gnu::nothrow]] CFArrayRef _Nullable rasm_raw_sls_copy_spaces_for_windows(std::int32_t connection, std::uint32_t options, CFArrayRef windows) CF_RETURNS_RETAINED __asm__("_SLSCopySpacesForWindows")
    __attribute__((weak_import));
}

namespace {

template <typename Number>
auto ns_numbers(const std::span<const Number> items) -> NSArray<NSNumber*>* {
    NSMutableArray<NSNumber*>* const array = [NSMutableArray arrayWithCapacity:items.size()];
    std::ranges::for_each(items, [array](const Number value) { [array addObject:@(value)]; });
    return array;
}

template <typename MakeOp, typename Dispatch>
auto run_bridged_op(const std::invoke_result_t<Dispatch, SLSWindowManagementFallbackBridge*, NSObject*> fallback,
                    const Class _Nullable op_cls,
                    const SEL init_sel,
                    const SEL bridge_sel,
                    MakeOp&& make_op,
                    Dispatch&& dispatch) -> std::invoke_result_t<Dispatch, SLSWindowManagementFallbackBridge*, NSObject*> {
    SLSWindowManagementFallbackBridge* const bridge = Fallback_bridge::shared();
    if (bridge == nil || op_cls == Nil || ![op_cls instancesRespondToSelector:init_sel] || ![bridge respondsToSelector:bridge_sel]) {
        return fallback;
    }
    NSObject* const op = std::invoke(std::forward<MakeOp>(make_op));
    return op != nil ? std::invoke(std::forward<Dispatch>(dispatch), bridge, op) : fallback;
}

template <typename MakeOp>
auto perform_async_op(const Class _Nullable op_cls, const SEL init_sel, MakeOp&& make_op) -> bool {
    return run_bridged_op(false,
                          op_cls,
                          init_sel,
                          @selector(performAsynchronousBridgedWindowManagementOperation:),
                          std::forward<MakeOp>(make_op),
                          [](SLSWindowManagementFallbackBridge* const bridge, NSObject* const op) {
                              if ([bridge respondsToSelector:@selector(performWindowManagementBridgeTransactionUsingBlock:)]) {
                                  [bridge performWindowManagementBridgeTransactionUsingBlock:^{
                                      [bridge performAsynchronousBridgedWindowManagementOperation:op];
                                  }];
                              } else {
                                  [bridge performAsynchronousBridgedWindowManagementOperation:op];
                              }
                              return true;
                          });
}

template <typename MakeOp>
auto perform_sync_op(const Class _Nullable op_cls, const SEL init_sel, MakeOp&& make_op) -> NSObject* _Nullable {
    return run_bridged_op(static_cast<NSObject* _Nullable>(nil),
                          op_cls,
                          init_sel,
                          @selector(performSynchronousBridgedWindowManagementOperation:),
                          std::forward<MakeOp>(make_op),
                          [](SLSWindowManagementFallbackBridge* const bridge, NSObject* const op) { return [bridge performSynchronousBridgedWindowManagementOperation:op]; });
}

auto destroy_space_via_bridge(const std::uint64_t space_id) -> bool {
    return perform_async_op([SLSBridgedSpaceDestroyOperation class], @selector(initWithSpaceID:), [&] { return [[SLSBridgedSpaceDestroyOperation alloc] initWithSpaceID:space_id]; });
}

auto create_space_direct(const std::int32_t connection, const std::uint32_t options, const std::int32_t level, rasm_sls_unmanaged_space& out_space) -> std::int32_t {
    const std::uint64_t space_id = rasm_raw_sls_space_create(connection, static_cast<std::int32_t>(options), nullptr);
    if (space_id == 0ULL) {
        return static_cast<std::int32_t>(kCGErrorFailure);
    }
    const std::int32_t level_status = rasm_raw_sls_space_set_absolute_level(connection, space_id, level);
    const bool level_verified = level_status == kCGErrorSuccess && (&rasm_raw_sls_space_get_absolute_level == nullptr || rasm_raw_sls_space_get_absolute_level(connection, space_id) == level);
    if (!level_verified) {
        const std::int32_t cleanup_status = &rasm_raw_sls_space_destroy != nullptr ? rasm_raw_sls_space_destroy(connection, space_id) : static_cast<std::int32_t>(kCGErrorSuccess);
        return level_status != kCGErrorSuccess ? level_status : (cleanup_status != kCGErrorSuccess ? cleanup_status : static_cast<std::int32_t>(kCGErrorFailure));
    }
    out_space = rasm_sls_unmanaged_space{
        .space_id = space_id,
        .connection = connection,
        .flags = 0U,
    };
    return static_cast<std::int32_t>(kCGErrorSuccess);
}

auto create_space_via_bridge(const std::int32_t connection, const std::uint32_t options, const std::int32_t level, rasm_sls_unmanaged_space& out_space) -> std::int32_t {
    NSObject* const result =
        perform_sync_op([SLSBridgedSpaceCreateOperation class], @selector(initWithOptions:values:), [&] { return [[SLSBridgedSpaceCreateOperation alloc] initWithOptions:options values:nil]; });
    const std::uint64_t space_id = (result != nil && [result respondsToSelector:@selector(spaceID)]) ? static_cast<SLSBridgedWindowManagementOperationSpaceIDResult*>(result).spaceID : 0ULL;
    if (space_id == 0ULL) {
        return static_cast<std::int32_t>(kCGErrorNotImplemented);
    }
    const bool level_set = perform_async_op(
        [SLSBridgedSpaceSetAbsoluteLevelOperation class], @selector(initWithSpaceID:level:), [&] { return [[SLSBridgedSpaceSetAbsoluteLevelOperation alloc] initWithSpaceID:space_id level:level]; });
    if (!level_set) {
        return destroy_space_via_bridge(space_id) ? static_cast<std::int32_t>(kCGErrorFailure) : static_cast<std::int32_t>(kCGErrorNotImplemented);
    }
    out_space = rasm_sls_unmanaged_space{
        .space_id = space_id,
        .connection = connection,
        .flags = k_space_flag_bridge,
    };
    return static_cast<std::int32_t>(kCGErrorSuccess);
}

}

extern "C" bool rasm_sls_spaces_available_check() noexcept {
    return rasm::private_spi::contain(false, [] {
        const bool direct_available = &rasm_raw_sls_space_create != nullptr && &rasm_raw_sls_space_destroy != nullptr && &rasm_raw_sls_space_set_absolute_level != nullptr;
        return direct_available || Fallback_bridge::available();
    });
}

extern "C" std::int32_t rasm_sls_unmanaged_space_create(const std::int32_t connection, const std::uint32_t options, const std::int32_t level, rasm_sls_unmanaged_space* const out_space) noexcept {
    return rasm::private_spi::contain(static_cast<std::int32_t>(kCGErrorNotImplemented), [&] {
        *out_space = {};
        return (&rasm_raw_sls_space_create != nullptr && &rasm_raw_sls_space_set_absolute_level != nullptr) ? create_space_direct(connection, options, level, *out_space)
                                                                                                            : create_space_via_bridge(connection, options, level, *out_space);
    });
}

extern "C" void rasm_sls_unmanaged_space_destroy(const rasm_sls_unmanaged_space space) noexcept {
    rasm::private_spi::contain([&] {
        if (space.space_id == 0ULL) {
            return;
        }
        const bool direct_destroyed =
            (space.flags & k_space_flag_bridge) == 0U && &rasm_raw_sls_space_destroy != nullptr && rasm_raw_sls_space_destroy(space.connection, space.space_id) == kCGErrorSuccess;
        if (!direct_destroyed && !destroy_space_via_bridge(space.space_id)) {
            return;
        }
    });
}

extern "C" std::int32_t rasm_sls_space_destroy(const std::int32_t connection, const std::uint64_t space_id) noexcept {
    return rasm::private_spi::contain(static_cast<std::int32_t>(kCGErrorNotImplemented), [&] {
        if (space_id == 0ULL) {
            return static_cast<std::int32_t>(kCGErrorIllegalArgument);
        }
        if (&rasm_raw_sls_space_destroy != nullptr) {
            return rasm_raw_sls_space_destroy(connection, space_id);
        }
        return destroy_space_via_bridge(space_id) ? static_cast<std::int32_t>(kCGErrorSuccess) : static_cast<std::int32_t>(kCGErrorNotImplemented);
    });
}

extern "C" bool rasm_sls_space_windows_add_and_remove(
    const std::int32_t connection, const std::uint64_t space_id, const std::uint32_t* const window_ids, const std::size_t count, const std::uint32_t options) noexcept {
    return rasm::private_spi::contain(false, [&] {
        NSArray<NSNumber*>* const windows = ns_numbers(rasm::private_spi::span_of(window_ids, count));
        if (&rasm_raw_sls_space_add_windows_and_remove_from_spaces != nullptr) {
            rasm_raw_sls_space_add_windows_and_remove_from_spaces(connection, space_id, (__bridge CFArrayRef)windows, options);
            return true;
        }
        return perform_async_op([SLSBridgedSpaceAddWindowsAndRemoveFromSpacesOperation class], @selector(initWithSpaceID:windows:options:), [&] {
            return [[SLSBridgedSpaceAddWindowsAndRemoveFromSpacesOperation alloc] initWithSpaceID:space_id windows:windows options:options];
        });
    });
}

extern "C" bool rasm_sls_space_windows_move(const std::int32_t connection, const std::uint32_t* const window_ids, const std::size_t count, const std::uint64_t space_id) noexcept {
    return rasm::private_spi::contain(false, [&] {
        NSArray<NSNumber*>* const windows = ns_numbers(rasm::private_spi::span_of(window_ids, count));
        if (&rasm_raw_sls_move_windows_to_managed_space != nullptr) {
            rasm_raw_sls_move_windows_to_managed_space(connection, (__bridge CFArrayRef)windows, space_id);
            return true;
        }
        return perform_async_op([SLSBridgedMoveWindowsToManagedSpaceOperation class], @selector(initWithWindows:spaceID:), [&] {
            return [[SLSBridgedMoveWindowsToManagedSpaceOperation alloc] initWithWindows:windows spaceID:space_id];
        });
    });
}

extern "C" bool rasm_sls_space_windows_remove(
    const std::int32_t connection, const std::uint32_t* const window_ids, const std::size_t count, const std::uint64_t* const space_ids, const std::size_t space_count) noexcept {
    return rasm::private_spi::contain(false, [&] {
        NSArray<NSNumber*>* const windows = ns_numbers(rasm::private_spi::span_of(window_ids, count));
        NSArray<NSNumber*>* const spaces = ns_numbers(rasm::private_spi::span_of(space_ids, space_count));
        if (&rasm_raw_sls_remove_windows_from_spaces != nullptr) {
            rasm_raw_sls_remove_windows_from_spaces(connection, (__bridge CFArrayRef)windows, (__bridge CFArrayRef)spaces);
            return true;
        }
        return perform_async_op([SLSBridgedRemoveWindowsFromSpacesOperation class], @selector(initWithWindows:spaces:), [&] {
            return [[SLSBridgedRemoveWindowsFromSpacesOperation alloc] initWithWindows:windows spaces:spaces];
        });
    });
}

extern "C" bool rasm_sls_managed_display_space_set(const std::int32_t connection, const CFStringRef display_uuid, const std::uint64_t space_id) noexcept {
    return rasm::private_spi::contain(false, [&] {
        if (&rasm_raw_sls_managed_display_set_current_space != nullptr) {
            rasm_raw_sls_managed_display_set_current_space(connection, display_uuid, space_id);
            return true;
        }
        return perform_async_op([SLSBridgedManagedDisplaySetCurrentSpaceOperation class], @selector(initWithDisplayIdentifier:spaceID:), [&] {
            return [[SLSBridgedManagedDisplaySetCurrentSpaceOperation alloc] initWithDisplayIdentifier:(__bridge NSString*)display_uuid spaceID:space_id];
        });
    });
}

extern "C" bool rasm_sls_spaces_visibility_set(const std::int32_t connection, const std::uint64_t* const space_ids, const std::size_t count, const bool visible) noexcept {
    return rasm::private_spi::contain(false, [&] {
        NSArray<NSNumber*>* const spaces = ns_numbers(rasm::private_spi::span_of(space_ids, count));
        auto* const direct_fn = visible ? &rasm_raw_sls_show_spaces : &rasm_raw_sls_hide_spaces;
        if (direct_fn != nullptr) {
            direct_fn(connection, (__bridge CFArrayRef)spaces);
            return true;
        }
        return visible ? perform_async_op([SLSBridgedShowSpacesOperation class], @selector(initWithSpaces:), [&] { return [[SLSBridgedShowSpacesOperation alloc] initWithSpaces:spaces]; })
                       : perform_async_op([SLSBridgedHideSpacesOperation class], @selector(initWithSpaces:), [&] { return [[SLSBridgedHideSpacesOperation alloc] initWithSpaces:spaces]; });
    });
}

extern "C" CFArrayRef _Nullable rasm_sls_window_spaces_copy(const std::int32_t connection, const std::uint32_t* const window_ids, const std::size_t count, const std::uint32_t options) noexcept {
    return rasm::private_spi::contain(
        nullptr, [&]->CFArrayRef _Nullable {
            NSArray<NSNumber*>* const windows = ns_numbers(rasm::private_spi::span_of(window_ids, count));
            if (&rasm_raw_sls_copy_spaces_for_windows != nullptr) {
                return rasm_raw_sls_copy_spaces_for_windows(connection, options, (__bridge CFArrayRef)windows);
            }
            NSObject* const result = perform_sync_op([SLSBridgedCopySpacesForWindowsOperation class], @selector(initWithOptions:windows:), [&] {
                return [[SLSBridgedCopySpacesForWindowsOperation alloc] initWithOptions:options windows:windows];
            });
            if (result == nil || ![result respondsToSelector:@selector(numbers)]) {
                return nullptr;
            }
            NSArray<NSNumber*>* const numbers = static_cast<SLSBridgedWindowManagementOperationNumbersResult*>(result).numbers;
            return numbers != nil ? (__bridge_retained CFArrayRef)numbers : nullptr;
        });
}
