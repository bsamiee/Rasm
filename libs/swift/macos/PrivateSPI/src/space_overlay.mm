#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <CoreFoundation/CFArray.h>
#include <CoreFoundation/CFDictionary.h>
#include <CoreGraphics/CGError.h>
#import <Foundation/NSArray.h>
#import <Foundation/NSObject.h>
#import <Foundation/NSValue.h>

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <span>
#include <type_traits>
#include <utility>

#include "boundary.hpp"
#include "window_overlay.h"

// --- [TYPES] ---------------------------------------------------------------------------

__attribute__((objc_runtime_visible))
@interface SLSWindowManagementFallbackBridge : NSObject
- (nullable NSObject*)performSynchronousBridgedWindowManagementOperation:(NSObject*)operation;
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
@interface SLSBridgedCopyManagedDisplaySpacesOperation : NSObject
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
@interface SLSBridgedWindowManagementOperationPropertyListArrayResult : NSObject
@property (readonly, nullable) NSArray* propertyListArray;
@end

__attribute__((objc_runtime_visible))
@interface SLSBridgedWindowManagementOperationNumbersResult : NSObject
@property (readonly, nullable) NSArray<NSNumber*>* numbers;
@end

// --- [CONSTANTS] -----------------------------------------------------------------------

extern "C" {

[[gnu::nothrow]] std::uint64_t rasm_raw_sls_space_create(std::int32_t connection, std::int32_t flags, CFDictionaryRef _Nullable values) __asm__("_SLSSpaceCreate") __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_sls_space_destroy(std::int32_t connection, std::uint64_t space_id) __asm__("_SLSSpaceDestroy") __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_sls_space_set_absolute_level(std::int32_t connection, std::uint64_t space_id, std::int32_t level) __asm__("_SLSSpaceSetAbsoluteLevel")
    __attribute__((weak_import));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

auto make_bridge() -> SLSWindowManagementFallbackBridge* _Nullable {
    const Class bridge_cls = [SLSWindowManagementFallbackBridge class];
    return bridge_cls != Nil ? [[SLSWindowManagementFallbackBridge alloc] init] : nil;
}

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
    SLSWindowManagementFallbackBridge* const bridge = make_bridge();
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
                              [bridge performAsynchronousBridgedWindowManagementOperation:op];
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

}

extern "C" bool rasm_space_overlay_bridge_available_check() noexcept {
    return rasm::private_spi::contain(false, [] {
        const Class bridge = [SLSWindowManagementFallbackBridge class];
        return bridge != Nil && [bridge instancesRespondToSelector:@selector(performSynchronousBridgedWindowManagementOperation:)] &&
               [bridge instancesRespondToSelector:@selector(performAsynchronousBridgedWindowManagementOperation:)] && [SLSBridgedSpaceCreateOperation class] != Nil &&
               [SLSBridgedSpaceDestroyOperation class] != Nil && [SLSBridgedSpaceSetAbsoluteLevelOperation class] != Nil && [SLSBridgedSpaceAddWindowsAndRemoveFromSpacesOperation class] != Nil &&
               [SLSBridgedMoveWindowsToManagedSpaceOperation class] != Nil && [SLSBridgedRemoveWindowsFromSpacesOperation class] != Nil && [SLSBridgedCopyManagedDisplaySpacesOperation class] != Nil &&
               [SLSBridgedCopySpacesForWindowsOperation class] != Nil;
    });
}

extern "C" std::uint64_t rasm_space_overlay_space_create(const std::uint32_t options) noexcept {
    return rasm::private_spi::contain(0ULL, [&] {
        NSObject* const result =
            perform_sync_op([SLSBridgedSpaceCreateOperation class], @selector(initWithOptions:values:), [&] { return [[SLSBridgedSpaceCreateOperation alloc] initWithOptions:options values:nil]; });
        return (result != nil && [result respondsToSelector:@selector(spaceID)]) ? static_cast<SLSBridgedWindowManagementOperationSpaceIDResult*>(result).spaceID : 0ULL;
    });
}

extern "C" bool rasm_space_overlay_space_destroy(const std::uint64_t space_id) noexcept {
    return rasm::private_spi::contain(false, [&] {
        return perform_async_op([SLSBridgedSpaceDestroyOperation class], @selector(initWithSpaceID:), [&] { return [[SLSBridgedSpaceDestroyOperation alloc] initWithSpaceID:space_id]; });
    });
}

extern "C" bool rasm_space_overlay_space_level_set(const std::uint64_t space_id, const std::int32_t level) noexcept {
    return rasm::private_spi::contain(false, [&] {
        return perform_async_op([SLSBridgedSpaceSetAbsoluteLevelOperation class], @selector(initWithSpaceID:level:), [&] {
            return [[SLSBridgedSpaceSetAbsoluteLevelOperation alloc] initWithSpaceID:space_id level:level];
        });
    });
}

extern "C" bool rasm_space_overlay_windows_add_and_remove(const std::uint64_t space_id, const std::uint32_t* const window_ids, const std::size_t count, const std::uint32_t options) noexcept {
    return rasm::private_spi::contain(false, [&] {
        const auto windows = ns_numbers(rasm::private_spi::span_of(window_ids, count));
        return perform_async_op([SLSBridgedSpaceAddWindowsAndRemoveFromSpacesOperation class], @selector(initWithSpaceID:windows:options:), [&] {
            return [[SLSBridgedSpaceAddWindowsAndRemoveFromSpacesOperation alloc] initWithSpaceID:space_id windows:windows options:options];
        });
    });
}

extern "C" bool rasm_space_overlay_windows_move(const std::uint32_t* const window_ids, const std::size_t count, const std::uint64_t space_id) noexcept {
    return rasm::private_spi::contain(false, [&] {
        const auto windows = ns_numbers(rasm::private_spi::span_of(window_ids, count));
        return perform_async_op([SLSBridgedMoveWindowsToManagedSpaceOperation class], @selector(initWithWindows:spaceID:), [&] {
            return [[SLSBridgedMoveWindowsToManagedSpaceOperation alloc] initWithWindows:windows spaceID:space_id];
        });
    });
}

extern "C" bool rasm_space_overlay_windows_remove(const std::uint32_t* const window_ids, const std::size_t count, const std::uint64_t* const space_ids, const std::size_t space_count) noexcept {
    return rasm::private_spi::contain(false, [&] {
        const auto windows = ns_numbers(rasm::private_spi::span_of(window_ids, count));
        const auto spaces = ns_numbers(rasm::private_spi::span_of(space_ids, space_count));
        return perform_async_op([SLSBridgedRemoveWindowsFromSpacesOperation class], @selector(initWithWindows:spaces:), [&] {
            return [[SLSBridgedRemoveWindowsFromSpacesOperation alloc] initWithWindows:windows spaces:spaces];
        });
    });
}

extern "C" CFArrayRef _Nullable rasm_space_overlay_managed_display_spaces_copy() noexcept {
    return rasm::private_spi::contain(
        nullptr, [&]->CFArrayRef _Nullable {
            NSObject* const result = perform_sync_op([SLSBridgedCopyManagedDisplaySpacesOperation class], @selector(init), [] { return [[SLSBridgedCopyManagedDisplaySpacesOperation alloc] init]; });
            if (result == nil || ![result respondsToSelector:@selector(propertyListArray)]) {
                return nullptr;
            }
            NSArray* const array = static_cast<SLSBridgedWindowManagementOperationPropertyListArrayResult*>(result).propertyListArray;
            return array != nil ? (__bridge_retained CFArrayRef)array : nullptr;
        });
}

extern "C" CFArrayRef _Nullable rasm_space_overlay_window_spaces_copy(const std::uint32_t* const window_ids, const std::size_t count, const std::uint32_t options) noexcept {
    return rasm::private_spi::contain(
        nullptr, [&]->CFArrayRef _Nullable {
            const auto windows = ns_numbers(rasm::private_spi::span_of(window_ids, count));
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

extern "C" std::uint64_t rasm_space_overlay_lock_space_create(const std::int32_t connection, const std::int32_t level) noexcept {
    return rasm::private_spi::contain(0ULL, [&] {
        if (&rasm_raw_sls_space_create == nullptr || &rasm_raw_sls_space_set_absolute_level == nullptr) {
            return 0ULL;
        }
        const std::uint64_t space_id = rasm_raw_sls_space_create(connection, 1, nullptr);
        if (space_id == 0ULL) {
            return 0ULL;
        }
        if (rasm_raw_sls_space_set_absolute_level(connection, space_id, level) == kCGErrorSuccess) {
            return space_id;
        }
        if (&rasm_raw_sls_space_destroy != nullptr) {
            const std::int32_t _ = rasm_raw_sls_space_destroy(connection, space_id);
        }
        return 0ULL;
    });
}

extern "C" std::int32_t rasm_space_overlay_lock_space_destroy(const std::int32_t connection, const std::uint64_t space_id) noexcept {
    return rasm::private_spi::contain(static_cast<std::int32_t>(kCGErrorNotImplemented),
                                      [&] { return &rasm_raw_sls_space_destroy != nullptr ? rasm_raw_sls_space_destroy(connection, space_id) : static_cast<std::int32_t>(kCGErrorNotImplemented); });
}
