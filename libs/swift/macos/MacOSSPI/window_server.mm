#include "window_server.h"

#include <algorithm>
#include <bit>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <memory>
#include <mutex>
#include <optional>
#include <span>
#include <type_traits>
#include <utility>
#include <vector>

#include <CoreFoundation/CFArray.h>
#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFCGTypes.h>
#include <CoreFoundation/CFData.h>
#include <CoreFoundation/CFDictionary.h>
#include <CoreFoundation/CFNumber.h>
#include <CoreFoundation/CFString.h>
#include <CoreGraphics/CGError.h>
#include <CoreGraphics/CGEventTypes.h>
#include <CoreGraphics/CGImage.h>
#include <CoreGraphics/CGWindow.h>
#import <Foundation/NSArray.h>
#import <Foundation/NSData.h>
#import <Foundation/NSDictionary.h>
#import <Foundation/NSObjCRuntime.h>
#import <Foundation/NSObject.h>
#import <Foundation/NSString.h>
#import <Foundation/NSUUID.h>
#import <Foundation/NSValue.h>
#include <objc/objc.h>
#include <os/log.h>
#include <ptrcheck.h>
#include <sys/types.h>

#include "runtime.hxx"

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

#define SLS_BRIDGED_OPERATION(name, ...) \
    @interface SLSBridged \
    ##name##Operation : NSObject - (nullable instancetype)__VA_ARGS__; \
    @end

SLS_BRIDGED_OPERATION(SpaceCreate, initWithOptions : (std::uint32_t)options values : (nullable NSDictionary*)values)
SLS_BRIDGED_OPERATION(SpaceDestroy, initWithSpaceID : (std::uint64_t)space_id)
SLS_BRIDGED_OPERATION(SpaceSetAbsoluteLevel, initWithSpaceID : (std::uint64_t)space_id level : (std::int32_t)level)
SLS_BRIDGED_OPERATION(SpaceGetAbsoluteLevel, initWithSpaceID : (std::uint64_t)space_id)
SLS_BRIDGED_OPERATION(SpaceCopyName, initWithSpaceID : (std::uint64_t)space_id)
SLS_BRIDGED_OPERATION(SpaceSetName, initWithSpaceID : (std::uint64_t)space_id name : (NSString*)name)
SLS_BRIDGED_OPERATION(SpaceAddWindowsAndRemoveFromSpaces, initWithSpaceID : (std::uint64_t)space_id windows : (NSArray<NSNumber*>*)windows options : (std::uint32_t)options)
SLS_BRIDGED_OPERATION(RemoveWindowsFromSpaces, initWithWindows : (NSArray<NSNumber*>*)windows spaces : (NSArray<NSNumber*>*)spaces)
SLS_BRIDGED_OPERATION(MoveWindowsToManagedSpace, initWithWindows : (NSArray<NSNumber*>*)windows spaceID : (std::uint64_t)space_id)
SLS_BRIDGED_OPERATION(ManagedDisplaySetCurrentSpace, initWithDisplayIdentifier : (NSString*)display_identifier spaceID : (std::uint64_t)space_id)
SLS_BRIDGED_OPERATION(ShowSpaces, initWithSpaces : (NSArray<NSNumber*>*)spaces)
SLS_BRIDGED_OPERATION(HideSpaces, initWithSpaces : (NSArray<NSNumber*>*)spaces)
SLS_BRIDGED_OPERATION(CopySpaces, initWithOptions : (std::uint32_t)options)
SLS_BRIDGED_OPERATION(CopySpacesForWindows, initWithOptions : (std::uint32_t)options windows : (NSArray<NSNumber*>*)windows)
SLS_BRIDGED_OPERATION(CopyWindowsWithOptionsAndTags,
    initWithOwner : (std::uint32_t)owner spaces : (NSArray<NSNumber*>*)spaces options : (std::uint32_t)options setTags : (const std::uint64_t*)set_tags clearedTags : (
        const std::uint64_t*)cleared_tags)

#undef SLS_BRIDGED_OPERATION

#pragma clang attribute pop

// --- [OPERATIONS] ----------------------------------------------------------------------

extern "C" {
[[clang::weak_import, gnu::nothrow]] void SLEventSetAuthenticationMessage(CGEventRef event, SLSEventAuthenticationMessage* message);
[[clang::weak_import]] std::uint64_t SLSSpaceCreate(sls_connection_id connection, std::uintptr_t options, CFDictionaryRef values);
[[clang::weak_import]] void SLSSpaceDestroy(sls_connection_id connection, std::uint64_t space);
[[clang::weak_import]] std::int32_t SLSSpaceGetAbsoluteLevel(sls_connection_id connection, std::uint64_t space);
[[clang::weak_import]] NSString* _Nullable SLSSpaceCopyName(sls_connection_id connection, std::uint64_t space) NS_RETURNS_RETAINED;
[[clang::weak_import]] CGError SLSSpaceSetName(sls_connection_id connection, std::uint64_t space, NSString* name);
[[clang::weak_import]] void SLSSpaceAddWindowsAndRemoveFromSpaces(sls_connection_id connection, std::uint64_t space, NSArray<NSNumber*>* windows, std::uint32_t options);
[[clang::weak_import]] void SLSRemoveWindowsFromSpaces(sls_connection_id connection, NSArray<NSNumber*>* windows, NSArray<NSNumber*>* spaces);
[[clang::weak_import]] void SLSMoveWindowsToManagedSpace(sls_connection_id connection, NSArray<NSNumber*>* windows, std::uint64_t space);
[[clang::weak_import]] void SLSManagedDisplaySetCurrentSpace(sls_connection_id connection, NSString* display, std::uint64_t space);
[[clang::weak_import]] void SLSShowSpaces(sls_connection_id connection, NSArray<NSNumber*>* spaces);
[[clang::weak_import]] void SLSHideSpaces(sls_connection_id connection, NSArray<NSNumber*>* spaces);
[[clang::weak_import]] NSArray<NSNumber*>* _Nullable SLSCopySpaces(sls_connection_id connection, std::uint32_t options) NS_RETURNS_RETAINED;
[[clang::weak_import]] NSArray<NSNumber*>* _Nullable SLSCopySpacesForWindows(sls_connection_id connection, std::uint32_t options, NSArray<NSNumber*>* windows) NS_RETURNS_RETAINED;

[[clang::weak_import]] NSArray<NSNumber*>* _Nullable SLSCopyWindowsWithOptionsAndTags(
    sls_connection_id connection, std::uint32_t owner, NSArray<NSNumber*>* spaces, std::uint32_t options, std::uint64_t* CF_NOESCAPE set_tags, std::uint64_t* CF_NOESCAPE clear_tags)
    NS_RETURNS_RETAINED;
}

// --- [EVENTS]

extern "C" bool sl_event_set_authentication_message(const CGEventRef event, const pid_t pid, const std::uint32_t version) noexcept {
    return spi::contain(false, [&] {
        [[clang::no_destroy]] static const Class issuer =
            &SLEventRecordPointer != nullptr && &SLEventSetAuthenticationMessage != nullptr
                ? spi::answering<SLSEventAuthenticationMessage*, const void*, pid_t, std::uint32_t>(SLSEventAuthenticationMessage.class, @selector(messageWithEventRecord:pid:version:))
                : Nil;
        const void* const record = issuer != Nil ? SLEventRecordPointer(event) : nullptr;
        const auto authenticate = [event](SLSEventAuthenticationMessage* message) {
            SLEventSetAuthenticationMessage(event, message);
            return true;
        };
        SLSEventAuthenticationMessage* const message = record != nullptr ? [issuer messageWithEventRecord:record pid:pid version:version] : nil;
        return message != nil && authenticate(message);
    });
}

// --- [CURSORS]

extern "C" {
[[clang::weak_import]] CGError SLSGetGlobalCursorDataSize(sls_connection_id connection, std::int32_t* CF_NOESCAPE length);
[[clang::weak_import]] CGError SLSGetGlobalCursorData(sls_connection_id connection,
    void* __sized_by_or_null(*length) _Nullable CF_NOESCAPE data,
    std::int32_t* CF_NOESCAPE length,
    std::int32_t* CF_NOESCAPE row_bytes,
    CGRect* CF_NOESCAPE bounds,
    CGPoint* CF_NOESCAPE hot_spot,
    std::int32_t* CF_NOESCAPE depth,
    std::int32_t* CF_NOESCAPE components,
    std::int32_t* CF_NOESCAPE bits);
[[clang::weak_import]] CGError SLSGetSystemDefinedCursorDataSize(sls_connection_id connection, std::int32_t cursor, std::int32_t* CF_NOESCAPE length);
[[clang::weak_import]] CGError SLSGetSystemDefinedCursorData(sls_connection_id connection,
    std::int32_t cursor,
    void* __sized_by_or_null(*length) _Nullable CF_NOESCAPE data,
    std::int32_t* CF_NOESCAPE length,
    std::int32_t* CF_NOESCAPE row_bytes,
    CGRect* CF_NOESCAPE bounds,
    CGPoint* CF_NOESCAPE hot_spot,
    std::int32_t* CF_NOESCAPE depth,
    std::int32_t* CF_NOESCAPE components,
    std::int32_t* CF_NOESCAPE bits);
[[clang::weak_import]] CGError CoreCursorGetDataSize(sls_connection_id connection, std::int32_t cursor, std::int32_t* CF_NOESCAPE length);
[[clang::weak_import]] CGError CoreCursorGetData(sls_connection_id connection,
    std::int32_t cursor,
    void* __sized_by_or_null(*length) _Nullable CF_NOESCAPE data,
    std::int32_t* CF_NOESCAPE length,
    std::int32_t* CF_NOESCAPE row_bytes,
    CGSize* CF_NOESCAPE size,
    CGPoint* CF_NOESCAPE hot_spot,
    std::int32_t* CF_NOESCAPE depth,
    std::int32_t* CF_NOESCAPE components,
    std::int32_t* CF_NOESCAPE bits,
    std::int32_t* CF_NOESCAPE frames,
    std::int32_t* CF_NOESCAPE duration);
}

extern "C" CFDataRef _Nullable sls_copy_cursor_data(
    const sls_connection_id connection, const sls_cursor_source source, const std::int32_t cursor, sls_cursor_format* const CF_NOESCAPE format) noexcept {
    const auto copy = [format](const bool available, const auto measure, const auto read, auto* const extent, auto* const... timing) {
        std::int32_t capacity = 0;
        const bool measured = available && measure(&capacity) == kCGErrorSuccess && capacity > 0;
        NSMutableData* const data = measured ? [NSMutableData dataWithLength:static_cast<NSUInteger>(capacity)] : nil;
        std::int32_t length = capacity;
        const bool copied =
            data != nil && read(data.mutableBytes, &length, &format->row_bytes, extent, &format->hot_spot, &format->depth, &format->components, &format->bits, timing...) == kCGErrorSuccess;
        const bool complete = copied && length > 0 && length <= capacity;
        data.length = complete ? static_cast<NSUInteger>(length) : 0;
        return complete ? (__bridge_retained CFDataRef)data : nullptr;
    };
    return spi::contain(nullptr, [&] {
        switch (source) {
        case sls_cursor_source_global: {
            const bool available = &SLSGetGlobalCursorDataSize != nullptr && &SLSGetGlobalCursorData != nullptr;
            return copy(available, std::bind_front(SLSGetGlobalCursorDataSize, connection), std::bind_front(SLSGetGlobalCursorData, connection), &format->bounds);
        }
        case sls_cursor_source_core: {
            const bool available = &CoreCursorGetDataSize != nullptr && &CoreCursorGetData != nullptr;
            const auto read = std::bind_front(CoreCursorGetData, connection, cursor);
            return copy(available, std::bind_front(CoreCursorGetDataSize, connection, cursor), read, &format->bounds.size, &format->frames, &format->duration);
        }
        case sls_cursor_source_system: {
            const bool available = &SLSGetSystemDefinedCursorDataSize != nullptr && &SLSGetSystemDefinedCursorData != nullptr;
            const auto read = std::bind_front(SLSGetSystemDefinedCursorData, connection, cursor);
            return copy(available, std::bind_front(SLSGetSystemDefinedCursorDataSize, connection, cursor), read, &format->bounds);
        }
        }
        __builtin_verbose_trap("window_server", "cursor source outside its enumeration");
    });
}

// --- [WINDOWS]

extern "C" {
[[clang::weak_import]] CGError SLSFindWindowAndOwner(sls_connection_id connection,
    CGWindowID relative,
    std::int32_t order,
    std::int32_t other,
    const CGPoint* CF_NOESCAPE point,
    CGPoint* CF_NOESCAPE location,
    CGWindowID* CF_NOESCAPE window,
    sls_connection_id* CF_NOESCAPE owner);
[[clang::weak_import]] CGError SLSFindWindowByGeometry(sls_connection_id connection,
    CGWindowID relative,
    std::int32_t order,
    std::int32_t other,
    const CGPoint* CF_NOESCAPE point,
    CGPoint* CF_NOESCAPE location,
    CGWindowID* CF_NOESCAPE window,
    sls_connection_id* _Nullable CF_NOESCAPE owner);
}

extern "C" CGError sls_find_window(const sls_connection_id connection,
    const CGWindowID relative,
    const std::int32_t order,
    const std::int32_t other,
    const CGPoint point,
    CGPoint* const CF_NOESCAPE location,
    CGWindowID* const CF_NOESCAPE window,
    sls_connection_id* const CF_NOESCAPE owner) noexcept {
    struct Hit {
        CGPoint location;
        CGWindowID window;
        sls_connection_id owner;
    };

    struct Search {
        CGError status;
        Hit hit;
    };

    const auto find = [&](const auto search) {
        Hit hit{};
        const auto status = search != nullptr ? search(connection, relative, order, other, &point, &hit.location, &hit.window, &hit.owner) : kCGErrorNotImplemented;
        return Search{status, status == kCGErrorSuccess && hit.window != kCGNullWindowID ? hit : Hit{}};
    };
    const auto geometry = find(&SLSFindWindowByGeometry);
    const auto result = geometry.hit.window != kCGNullWindowID ? geometry : find(&SLSFindWindowAndOwner);
    *location = result.hit.location;
    *window = result.hit.window;
    *owner = result.hit.owner;
    return geometry.status == kCGErrorSuccess || result.status == kCGErrorNotImplemented ? geometry.status : result.status;
}

namespace {

auto window_list(const CFArrayRef _Nullable list) noexcept {
    constexpr auto release = [](const CFArrayRef array) static noexcept { CFRelease(array); };
    return std::unique_ptr<std::remove_pointer_t<CFArrayRef>, decltype(release)>{list};
}

}

extern "C" CGImageRef _Nullable sls_copy_window_image(const sls_connection_id connection, const CGWindowID window, const sls_capture_options options) noexcept {
    return spi::contain(
        nullptr, [&]()->CGImageRef _Nullable {
            const auto images = window_list(sls_hw_capture_window_list(connection, &window, 1, options));
            const auto* const item = images && CFArrayGetCount(images.get()) == 1 ? CFArrayGetValueAtIndex(images.get(), 0) : nullptr;
            return item != nullptr && CFGetTypeID(item) == CGImageGetTypeID() ? (__bridge_retained CGImageRef)(__bridge id)item : nullptr;
        });
}

extern "C" NSArray<NSNumber*>* _Nullable cg_window_list_identifiers(const CGWindowListOption option, const CGWindowID relative_to) noexcept {
    return spi::contain(nil, [&] {
        const auto list = window_list(CGWindowListCreate(option, relative_to));
        const auto collect = [&]() -> NSArray<NSNumber*>* {
            const auto count = CFArrayGetCount(list.get());
            NSMutableArray<NSNumber*>* const identifiers = [NSMutableArray arrayWithCapacity:static_cast<NSUInteger>(count)];
            const auto append = [](const void* value, void* context) static {
                const auto window = static_cast<CGWindowID>(std::bit_cast<std::uintptr_t>(value));
                [(__bridge NSMutableArray<NSNumber*>*)context addObject:@(window)];
            };
            CFArrayApplyFunction(list.get(), CFRangeMake(0, count), append, (__bridge void*)identifiers);
            return [identifiers copy];
        };
        return list ? collect() : nil;
    });
}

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

}

extern "C" CFArrayRef _Nullable cg_window_list_create_description(const CGWindowID* const _Nullable CF_NOESCAPE windows, const std::size_t count) noexcept {
    const auto describe = [](const std::span<const CGWindowID> ids) {
        std::vector<const void*> values(ids.size());
        std::ranges::transform(ids, values.begin(), [](const CGWindowID window) static { return std::bit_cast<const void*>(std::uintptr_t{window}); });
        const auto list = window_list(CFArrayCreate(kCFAllocatorDefault, values.data(), std::ssize(values), nullptr));
        return list ? CGWindowListCreateDescriptionFromArray(list.get()) : nullptr;
    };
    const auto ids = identifiers(windows, count);
    return ids ? spi::contain(nullptr, describe, *ids) : nullptr;
}

// --- [SPACES]

namespace {

constexpr cgs_space_mask every_space = cgs_space_mask_current | cgs_space_mask_other | cgs_space_mask_user | cgs_space_mask_system;

auto main_bridge() -> auto& {
    struct Bridge {
        SLSWindowManagementFallbackBridge* const target = [SLSWindowManagementFallbackBridge new];
        std::mutex gate;
    };

    [[clang::no_destroy]] static Bridge shared;
    return shared;
}

auto with_bridge(const sls_connection_id connection, const auto& operation) {
    const auto perform = [&] {
        auto& bridge = main_bridge();
        const std::scoped_lock held{bridge.gate};
        return bridge.target != nil ? operation(bridge.target) : decltype(operation(bridge.target)){};
    };
    return connection > 0 && connection == sls_main_connection_id() ? perform() : decltype(perform()){};
}

template <typename Kind>
auto snapshot(NSObject* const _Nullable reply) {
    return static_cast<Kind*>([reply isKindOfClass:[Kind class]] ? [reply copy] : nil);
}

auto requested_level(const skylight_space_request& request) noexcept -> std::optional<std::int32_t> {
    return request.type == cgs_space_type_unmanaged && !request.is_native ? std::optional{request.level} : std::nullopt;
}

#define SLS_SUPPORTS(name, initializer) [SLSBridged##name##Operation instancesRespondToSelector:@selector(initializer)]
#define SLS_OPERATION(name, initializer) (SLS_SUPPORTS(name, initializer) ? [SLSBridged##name##Operation alloc] : nil)

struct Spaces {
    sls_connection_id connection{};
    skylight_space_backend backend = skylight_space_backend_preferred;
    std::span<const CGWindowID> targets{};

    auto owns_targets() const -> bool {
        return std::ranges::all_of(targets, [this](const CGWindowID window) {
            sls_connection_id owner = 0;
            return sls_get_window_owner(connection, window, &owner) == kCGErrorSuccess && owner == connection;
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
    auto submit(std::invocable<sls_connection_id, Arguments...> auto native, std::invocable auto make_operation, const Arguments... arguments) const -> CGError {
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
    auto read(std::invocable<sls_connection_id, Arguments...> auto native, std::invocable auto make_operation, Extract extract, auto decode, const Arguments... arguments) const -> Result {
        const auto bridged = [&](SLSWindowManagementFallbackBridge* bridge) -> Result {
            NSObject* const operation = [bridge respondsToSelector:@selector(performSynchronousBridgedWindowManagementOperation:)] ? make_operation() : nil;
            return operation == nil ? Result{} : decode(extract([bridge performSynchronousBridgedWindowManagementOperation:operation]));
        };
        const auto direct = [&]() -> Result { return native != nullptr ? Result{decode(native(connection, arguments...))} : Result{}; };
        switch (backend) {
        case skylight_space_backend_native:
            return direct();
        case skylight_space_backend_fallback:
            return with_bridge(connection, bridged);
        case skylight_space_backend_preferred: {
            const auto answer = direct();
            return answer ? answer : with_bridge(connection, bridged);
        }
        }
        __builtin_unreachable();
    }

    template <typename... Arguments>
    auto numbers(std::invocable<sls_connection_id, Arguments...> auto native, std::invocable auto make_operation, const Arguments... arguments) const -> NSArray<NSNumber*>* _Nullable {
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

    auto listed(const cgs_space_mask options) const -> NSArray<NSNumber*>* _Nullable {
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
        const auto raise = [&](const std::int32_t level) {
            return submit(&SLSSpaceSetAbsoluteLevel, [&] { return [SLS_OPERATION(SpaceSetAbsoluteLevel, initWithSpaceID:level:) initWithSpaceID:space level:level]; }, space, level);
        };
        const auto raised = requested_level(request).transform(raise).value_or(kCGErrorSuccess);
        const auto identify = [&](NSString* title) {
            return submit(&SLSSpaceSetName, [&] { return [SLS_OPERATION(SpaceSetName, initWithSpaceID:name:) initWithSpaceID:space name:title]; }, space, title);
        };
        return raised == kCGErrorSuccess && marker != nil ? identify(marker) : raised;
    }
};

auto route(const sls_connection_id connection, const skylight_space_request& request, const bool recovers) -> std::optional<Spaces> {
    struct Access {
        bool reads;
        bool writes;
    };

    const bool levels = requested_level(request).has_value();
    const bool direct = &SLSSpaceCreate != nullptr && &SLSSpaceDestroy != nullptr && &SLSCopySpaces != nullptr
                        && (!levels || (&SLSSpaceSetAbsoluteLevel != nullptr && &SLSSpaceGetAbsoluteLevel != nullptr))
                        && (!recovers || (&SLSSpaceSetName != nullptr && &SLSSpaceCopyName != nullptr && &SLSCopyWindowsWithOptionsAndTags != nullptr))
                        && (!request.requires_binding || (&SLSSpaceAddWindowsAndRemoveFromSpaces != nullptr && &SLSCopySpacesForWindows != nullptr));
    const auto supports_bridge = [&] {
        const auto access = with_bridge(connection, [](SLSWindowManagementFallbackBridge* bridge) {
            return Access {
                .reads = [bridge respondsToSelector:@selector(performSynchronousBridgedWindowManagementOperation:)] == YES,
                .writes = [bridge respondsToSelector:@selector(performAsynchronousBridgedWindowManagementOperation:)] == YES
            };
        });
        return access.reads && access.writes && SLS_SUPPORTS(SpaceCreate, initWithOptions:values:) && SLS_SUPPORTS(SpaceDestroy, initWithSpaceID:) && SLS_SUPPORTS(CopySpaces, initWithOptions:)
               && (!levels || (SLS_SUPPORTS(SpaceSetAbsoluteLevel, initWithSpaceID:level:) && SLS_SUPPORTS(SpaceGetAbsoluteLevel, initWithSpaceID:)))
               && (!recovers
                   || (SLS_SUPPORTS(SpaceSetName, initWithSpaceID:name:) && SLS_SUPPORTS(SpaceCopyName, initWithSpaceID:)
                       && SLS_SUPPORTS(CopyWindowsWithOptionsAndTags, initWithOwner:spaces:options:setTags:clearedTags:)))
               && (!request.requires_binding || (SLS_SUPPORTS(SpaceAddWindowsAndRemoveFromSpaces, initWithSpaceID:windows:options:) && SLS_SUPPORTS(CopySpacesForWindows, initWithOptions:windows:)));
    };
    const bool bridged = !request.is_native && (!direct || recovers || request.type != cgs_space_type_unmanaged) && supports_bridge();
    return direct || bridged ? std::optional{Spaces{.connection = connection, .backend = bridged ? skylight_space_backend_fallback : skylight_space_backend_native}} : std::nullopt;
}

auto create(const Spaces& spaces, const skylight_space_request& request, const CFDictionaryRef supplied, NSString* const _Nullable marker) -> skylight_owned_space {
    const bool unmanaged = request.type == cgs_space_type_unmanaged;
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

extern "C" bool skylight_unmanaged_space_is_available(const sls_connection_id connection) noexcept {
    return connection > 0 && spi::contain(false, [&] { return route(connection, {.type = cgs_space_type_unmanaged, .requires_binding = true}, false).has_value(); });
}

extern "C" CGError skylight_space_create(const sls_connection_id connection,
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
    const bool managed = !request.is_native && request.type != cgs_space_type_unmanaged;
    const bool valid = connection > 0 && out_space->space_id == 0 && (!managed || request.dock > 0);
    return valid ? spi::contain(kCGErrorCannotComplete, [&] { return route(connection, request, recovery_name != nullptr).transform(acquire).value_or(kCGErrorNotImplemented); })
                 : kCGErrorIllegalArgument;
}

extern "C" void skylight_owned_space_destroy(const skylight_owned_space space) noexcept {
    const bool accepted = space.space_id == 0 || skylight_space_remove(space.connection, space.space_id, space.backend, nullptr) == kCGErrorSuccess;
    os_log_fault(accepted ? OS_LOG_DISABLED : OS_LOG_DEFAULT, "Could not submit Space removal %llu", space.space_id);
}

extern "C" CGError skylight_space_remove(const sls_connection_id connection, const std::uint64_t space_id, const skylight_space_backend backend, const CFStringRef _Nullable recovery_name) noexcept {
    const auto remove = [&] {
        const Spaces spaces{.connection = connection, .backend = backend};
        const auto recover = [&] {
            NSArray<NSNumber*>* const ids = spaces.listed(every_space);
            const auto owned = [&] { return [spaces.name(space_id) isEqualToString:(__bridge NSString*)recovery_name] && spaces.empty(space_id); };
            return ids == nil ? kCGErrorFailure : ![ids containsObject:@(space_id)] ? kCGErrorSuccess : owned() ? spaces.remove(space_id) : kCGErrorFailure;
        };
        return recovery_name == nullptr ? spaces.remove(space_id) : recover();
    };
    const bool valid = connection > 0 && space_id != 0 && (recovery_name == nullptr || backend != skylight_space_backend_preferred);
    return valid ? spi::contain(kCGErrorCannotComplete, remove) : kCGErrorIllegalArgument;
}

extern "C" CFArrayRef _Nullable skylight_spaces_copy(const sls_connection_id connection, const cgs_space_mask options, const skylight_space_backend backend) noexcept {
    return connection > 0 ? spi::contain(nullptr, [&] { return (__bridge_retained CFArrayRef)Spaces{.connection = connection, .backend = backend}.listed(options); }) : nullptr;
}

extern "C" CFArrayRef _Nullable skylight_window_spaces_copy(const sls_connection_id connection,
    const CGWindowID* const _Nullable CF_NOESCAPE window_ids,
    const std::size_t window_count,
    const cgs_space_mask options,
    const skylight_space_backend backend) noexcept {
    const auto query = [&](std::span<const CGWindowID> targets) {
        NSArray<NSNumber*>* const windows = boxed(targets);
        const auto operation = [&] { return [SLS_OPERATION(CopySpacesForWindows, initWithOptions:windows:) initWithOptions:options windows:windows]; };
        return (__bridge_retained CFArrayRef)Spaces{.connection = connection, .backend = backend}.numbers(&SLSCopySpacesForWindows, operation, options, windows);
    };
    const auto targets = identifiers(window_ids, window_count);
    return connection > 0 && targets ? spi::contain(nullptr, query, *targets) : nullptr;
}

extern "C" CFStringRef _Nullable skylight_space_name_copy(const sls_connection_id connection, const std::uint64_t space_id, const skylight_space_backend backend) noexcept {
    return connection > 0 && space_id != 0 ? spi::contain(nullptr, [&] { return (__bridge_retained CFStringRef)Spaces{.connection = connection, .backend = backend}.name(space_id); }) : nullptr;
}

extern "C" bool skylight_space_level(const sls_connection_id connection, const std::uint64_t space_id, const skylight_space_backend backend, std::int32_t* const CF_NOESCAPE out_level) noexcept {
    const auto read = [&] { return Spaces{.connection = connection, .backend = backend}.level(space_id); };
    const auto level = connection > 0 && space_id != 0 ? spi::contain(std::nullopt, read) : std::nullopt;
    *out_level = level.value_or(0);
    return level.has_value();
}

extern "C" CGError skylight_membership_change(const sls_connection_id connection,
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
    return !valid ? kCGErrorIllegalArgument : targets->empty() ? kCGErrorSuccess : spi::contain(kCGErrorCannotComplete, submit, *targets, *places);
}

extern "C" CGError skylight_display_space_set(const sls_connection_id connection, const CFStringRef display_identifier, const std::uint64_t space_id) noexcept {
    const auto submit = [&] {
        NSString* const display = [(__bridge NSString*)display_identifier copy];
        const auto operation = [&] { return [SLS_OPERATION(ManagedDisplaySetCurrentSpace, initWithDisplayIdentifier:spaceID:) initWithDisplayIdentifier:display spaceID:space_id]; };
        return Spaces{.connection = connection}.submit(&SLSManagedDisplaySetCurrentSpace, operation, display, space_id);
    };
    return space_id != 0 ? spi::contain(kCGErrorCannotComplete, submit) : kCGErrorIllegalArgument;
}

extern "C" CGError skylight_spaces_visibility_set(
    const sls_connection_id connection, const std::uint64_t* const _Nullable CF_NOESCAPE space_ids, const std::size_t count, const bool visible) noexcept {
    const auto submit = [&](std::span<const std::uint64_t> ids) {
        NSArray<NSNumber*>* const spaces = boxed(ids);
        const auto operation = [&]->NSObject* _Nullable {
            return visible ? [SLS_OPERATION(ShowSpaces, initWithSpaces:) initWithSpaces:spaces] : [SLS_OPERATION(HideSpaces, initWithSpaces:) initWithSpaces:spaces];
        };
        return Spaces{.connection = connection}.submit(visible ? &SLSShowSpaces : &SLSHideSpaces, operation, spaces);
    };
    const auto ids = identifiers(space_ids, count);
    return connection <= 0 || !ids ? kCGErrorIllegalArgument : ids->empty() ? kCGErrorSuccess : spi::contain(kCGErrorCannotComplete, submit, *ids);
}

#undef SLS_OPERATION
#undef SLS_SUPPORTS

#pragma clang assume_nonnull end
