#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include "sky_light_session.h"

#import <AppKit/NSCursor.h>
#include <CoreFoundation/CFArray.h>
#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFCGTypes.h>
#include <CoreFoundation/CFNumber.h>
#include <CoreFoundation/CFUUID.h>
#include <CoreGraphics/CGError.h>
#include <CoreGraphics/CGEventTypes.h>
#import <Foundation/NSObject.h>

#include <algorithm>
#include <array>
#include <bit>
#include <climits>
#include <cstddef>
#include <cstdint>
#include <optional>
#include <ranges>
#include <span>
#include <string_view>

#include "boundary.hpp"

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

struct Rasm_sls_event_record;

static_assert(sizeof(rasm_sls_space_notification_payload) == 16U);
static_assert(offsetof(rasm_sls_space_notification_payload, space_id) == 0U);
static_assert(offsetof(rasm_sls_space_notification_payload, window_id) == 8U);
static_assert(sizeof(rasm_sls_process_notification_payload) == 16U);
static_assert(offsetof(rasm_sls_process_notification_payload, pid) == 12U);
static_assert(sizeof(rasm_sls_corner_radii) == 32U);
static_assert(sizeof(rasm_sls_cursor_image_info) == 80U);

}

__attribute__((objc_runtime_visible))
@interface SLSEventAuthenticationMessage : NSObject
+ (nullable instancetype)messageWithEventRecord:(const Rasm_sls_event_record*)record pid:(std::int32_t)pid version:(std::uint32_t)version;
@end

@interface NSCursor (RASMSkyLightSession)
- (NSInteger)_coreCursorType;
@end

// --- [CONSTANTS] -----------------------------------------------------------------------

extern "C" {

[[gnu::nothrow]] std::int32_t rasm_raw_sls_main_connection_id() __asm__("_SLSMainConnectionID") __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_sls_new_connection(std::int32_t zero, std::int32_t* connection) __asm__("_SLSNewConnection") __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_sls_release_connection(std::int32_t connection) __asm__("_SLSReleaseConnection") __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_sls_connection_get_pid_and_version(std::int32_t connection, std::int32_t* pid, std::uint32_t* version) __asm__("_SLSConnectionGetPIDAndVersion")
    __attribute__((weak_import));

[[gnu::nothrow]] rasm_sls_transaction _Nullable rasm_raw_sls_transaction_create(std::int32_t connection) CF_RETURNS_RETAINED __asm__("_SLSTransactionCreate") __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_sls_transaction_commit(rasm_sls_transaction transaction, std::int32_t flags) __asm__("_SLSTransactionCommit") __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_sls_transaction_set_window_alpha(rasm_sls_transaction transaction, std::uint32_t window_id, float alpha) __asm__("_SLSTransactionSetWindowAlpha")
    __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_sls_transaction_set_window_transform(rasm_sls_transaction transaction,
                                                                            std::uint32_t window_id,
                                                                            std::int32_t not_used,
                                                                            std::int32_t flags,
                                                                            const CGAffineTransform* transform) __asm__("_SLSTransactionSetWindowTransform") __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t
rasm_raw_sls_transaction_order_window(rasm_sls_transaction transaction, std::uint32_t window_id, std::int32_t order, std::uint32_t relative_window_id) __asm__("_SLSTransactionOrderWindow")
    __attribute__((weak_import));

[[gnu::nothrow]] std::int32_t rasm_raw_sls_get_event_port(std::int32_t connection, std::uint32_t* port) __asm__("_SLSGetEventPort") __attribute__((weak_import));
[[gnu::nothrow]] CGEventRef _Nullable rasm_raw_sl_event_create_next_event(std::int32_t connection) CF_RETURNS_RETAINED __asm__("_SLEventCreateNextEvent") __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_sls_register_connection_notify_proc(std::int32_t connection,
                                                                           rasm_sls_connection_notify_callback callback,
                                                                           std::uint32_t notification,
                                                                           void* _Nullable context) __asm__("_SLSRegisterConnectionNotifyProc") __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_sls_remove_connection_notify_proc(std::int32_t connection,
                                                                         rasm_sls_connection_notify_callback callback,
                                                                         std::uint32_t notification,
                                                                         void* _Nullable context) __asm__("_SLSRemoveConnectionNotifyProc") __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_sls_request_notifications_for_windows(std::int32_t connection, const std::uint32_t* window_ids, std::int32_t count) __asm__("_SLSRequestNotificationsForWindows")
    __attribute__((weak_import));
[[gnu::nothrow]] void rasm_raw_sl_event_set_window_location(CGEventRef event, CGPoint location) __asm__("_SLEventSetWindowLocation") __attribute__((weak_import));
[[gnu::nothrow]] const Rasm_sls_event_record* _Nullable rasm_raw_sl_event_record_pointer(CGEventRef event) __asm__("_SLEventRecordPointer") __attribute__((weak_import));
[[gnu::nothrow]] void rasm_raw_sl_event_set_authentication_message(CGEventRef event, SLSEventAuthenticationMessage* message) __asm__("_SLEventSetAuthenticationMessage") __attribute__((weak_import));

[[gnu::nothrow]] rasm_sls_window_query_result _Nullable rasm_raw_sls_window_query_windows(std::int32_t connection, CFArrayRef window_ids, std::uint64_t options) CF_RETURNS_RETAINED
    __asm__("_SLSWindowQueryWindows") __attribute__((weak_import));
[[gnu::nothrow]] rasm_sls_window_iterator _Nullable rasm_raw_sls_window_query_result_copy_windows(rasm_sls_window_query_result result) CF_RETURNS_RETAINED __asm__("_SLSWindowQueryResultCopyWindows")
    __attribute__((weak_import));
[[gnu::nothrow]] bool rasm_raw_sls_window_iterator_advance(rasm_sls_window_iterator iterator) __asm__("_SLSWindowIteratorAdvance") __attribute__((weak_import));
[[gnu::nothrow]] std::uint32_t rasm_raw_sls_window_iterator_get_window_id(rasm_sls_window_iterator iterator) __asm__("_SLSWindowIteratorGetWindowID") __attribute__((weak_import));
[[gnu::nothrow]] std::uint32_t rasm_raw_sls_window_iterator_get_parent_id(rasm_sls_window_iterator iterator) __asm__("_SLSWindowIteratorGetParentID") __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_sls_window_iterator_get_pid(rasm_sls_window_iterator iterator) __asm__("_SLSWindowIteratorGetPID") __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_sls_window_iterator_get_level(rasm_sls_window_iterator iterator) __asm__("_SLSWindowIteratorGetLevel") __attribute__((weak_import));
[[gnu::nothrow]] CGRect rasm_raw_sls_window_iterator_get_bounds(rasm_sls_window_iterator iterator) __asm__("_SLSWindowIteratorGetBounds") __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_sls_window_iterator_get_owner(rasm_sls_window_iterator iterator) __asm__("_SLSWindowIteratorGetOwner") __attribute__((weak_import));
[[gnu::nothrow]] CFStringRef _Nullable rasm_raw_sls_window_iterator_copy_title(rasm_sls_window_iterator iterator) CF_RETURNS_RETAINED __asm__("_SLSWindowIteratorCopyTitle")
    __attribute__((weak_import));
[[gnu::nothrow]] std::uint32_t rasm_raw_sls_window_iterator_get_attributes(rasm_sls_window_iterator iterator) __asm__("_SLSWindowIteratorGetAttributes") __attribute__((weak_import));
[[gnu::nothrow]] float rasm_raw_sls_window_iterator_get_alpha(rasm_sls_window_iterator iterator) __asm__("_SLSWindowIteratorGetAlpha") __attribute__((weak_import));
[[gnu::nothrow]] std::uint64_t rasm_raw_sls_window_iterator_get_tags(rasm_sls_window_iterator iterator) __asm__("_SLSWindowIteratorGetTags") __attribute__((weak_import));
[[gnu::nothrow]] CFArrayRef _Nullable rasm_raw_sls_window_iterator_get_resolved_corner_radii(rasm_sls_window_iterator iterator) CF_RETURNS_RETAINED __asm__("_SLSWindowIteratorGetResolvedCornerRadii")
    __attribute__((weak_import));
[[gnu::nothrow]] rasm_sls_space_iterator _Nullable rasm_raw_sls_window_iterator_copy_spaces(rasm_sls_window_iterator iterator) CF_RETURNS_RETAINED __asm__("_SLSWindowIteratorCopySpaces")
    __attribute__((weak_import));

[[gnu::nothrow]] rasm_sls_managed_display_iterator _Nullable rasm_raw_sls_window_query_result_copy_managed_displays(rasm_sls_window_query_result result) CF_RETURNS_RETAINED
    __asm__("_SLSWindowQueryResultCopyManagedDisplays") __attribute__((weak_import));
[[gnu::nothrow]] bool rasm_raw_sls_managed_display_iterator_advance(rasm_sls_managed_display_iterator iterator) __asm__("_SLSManagedDisplayIteratorAdvance") __attribute__((weak_import));
[[gnu::nothrow]] CFUUIDBytes rasm_raw_sls_managed_display_iterator_get_uuid_bytes(rasm_sls_managed_display_iterator iterator) __asm__("_SLSManagedDisplayIteratorGetUUIDBytes")
    __attribute__((weak_import));
[[gnu::nothrow]] rasm_sls_space_iterator _Nullable rasm_raw_sls_managed_display_iterator_copy_managed_spaces(rasm_sls_managed_display_iterator iterator) CF_RETURNS_RETAINED
    __asm__("_SLSManagedDisplayIteratorCopyManagedSpaces") __attribute__((weak_import));
[[gnu::nothrow]] bool rasm_raw_sls_space_iterator_advance(rasm_sls_space_iterator iterator) __asm__("_SLSSpaceIteratorAdvance") __attribute__((weak_import));
[[gnu::nothrow]] std::uint64_t rasm_raw_sls_space_iterator_get_space_id(rasm_sls_space_iterator iterator) __asm__("_SLSSpaceIteratorGetSpaceID") __attribute__((weak_import));
[[gnu::nothrow]] std::uint32_t rasm_raw_sls_space_iterator_get_type(rasm_sls_space_iterator iterator) __asm__("_SLSSpaceIteratorGetType") __attribute__((weak_import));
[[gnu::nothrow]] std::uint64_t rasm_raw_sls_space_iterator_get_attributes(rasm_sls_space_iterator iterator) __asm__("_SLSSpaceIteratorGetAttributes") __attribute__((weak_import));

[[gnu::nothrow]] std::int32_t rasm_raw_sls_find_window_and_owner(std::int32_t connection,
                                                                 std::int32_t zero,
                                                                 std::int32_t one,
                                                                 std::int32_t other,
                                                                 const CGPoint* screen,
                                                                 CGPoint* local,
                                                                 std::uint32_t* window_id,
                                                                 std::int32_t* owner) __asm__("_SLSFindWindowAndOwner") __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_sls_find_window_by_geometry(std::int32_t connection,
                                                                   std::int32_t zero,
                                                                   std::int32_t one,
                                                                   std::int32_t other,
                                                                   const CGPoint* screen,
                                                                   CGPoint* local,
                                                                   std::uint32_t* window_id,
                                                                   std::int32_t* _Nullable owner) __asm__("_SLSFindWindowByGeometry") __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_cgs_new_region_with_rect(const CGRect* rect, CFTypeRef _Nullable CF_RETURNS_RETAINED* _Nonnull out_region) __asm__("_CGSNewRegionWithRect")
    __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t
rasm_raw_sls_new_window(std::int32_t connection, std::int32_t backing_type, float pos_x, float pos_y, CFTypeRef region, std::uint32_t* out_window_id) __asm__("_SLSNewWindow")
    __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_sls_release_window(std::int32_t connection, std::uint32_t window_id) __asm__("_SLSReleaseWindow") __attribute__((weak_import));

[[gnu::nothrow]] std::int32_t rasm_raw_sls_current_cursor_seed() __asm__("_SLSCurrentCursorSeed") __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_sls_get_current_cursor_location(std::int32_t connection, CGPoint* location) __asm__("_SLSGetCurrentCursorLocation") __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_sls_warp_cursor_position(std::int32_t connection, CGPoint location) __asm__("_SLSWarpCursorPosition") __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_sls_get_cursor_scale(std::int32_t connection, float* scale) __asm__("_SLSGetCursorScale") __attribute__((weak_import));
[[gnu::nothrow]] const char* _Nullable rasm_raw_sls_cursor_name_for_system_cursor(std::int32_t cursor) __asm__("_SLSCursorNameForSystemCursor") __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_sls_get_global_cursor_data_size(std::int32_t connection, std::int32_t* length) __asm__("_SLSGetGlobalCursorDataSize") __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_sls_get_global_cursor_data(std::int32_t connection,
                                                                  void* _Nullable data,
                                                                  std::int32_t* length,
                                                                  std::int32_t* _Nullable row_bytes,
                                                                  CGRect* bounds,
                                                                  CGPoint* hot_spot,
                                                                  std::int32_t* _Nullable depth,
                                                                  std::int32_t* _Nullable components,
                                                                  std::int32_t* _Nullable bits) __asm__("_SLSGetGlobalCursorData") __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_sls_get_system_defined_cursor_data_size(std::int32_t connection, std::int32_t cursor, std::int32_t* length) __asm__("_SLSGetSystemDefinedCursorDataSize")
    __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_sls_get_system_defined_cursor_data(std::int32_t connection,
                                                                          std::int32_t cursor,
                                                                          void* _Nullable data,
                                                                          std::int32_t* length,
                                                                          std::int32_t* _Nullable row_bytes,
                                                                          CGRect* bounds,
                                                                          CGPoint* hot_spot,
                                                                          std::int32_t* _Nullable depth,
                                                                          std::int32_t* _Nullable components,
                                                                          std::int32_t* _Nullable bits) __asm__("_SLSGetSystemDefinedCursorData") __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_core_cursor_get_data_size(std::int32_t connection, std::int32_t cursor, std::int32_t* length) __asm__("_CoreCursorGetDataSize") __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_core_cursor_get_data(std::int32_t connection,
                                                            std::int32_t cursor,
                                                            void* _Nullable data,
                                                            std::int32_t* length,
                                                            std::int32_t* _Nullable row_bytes,
                                                            CGSize* size,
                                                            CGPoint* _Nullable hot_spot,
                                                            std::int32_t* _Nullable depth,
                                                            std::int32_t* _Nullable components,
                                                            std::int32_t* _Nullable bits,
                                                            std::int32_t* frames,
                                                            std::int32_t* duration) __asm__("_CoreCursorGetData") __attribute__((weak_import));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

template <typename Value>
auto decode_field(const std::span<const std::byte> bytes, const std::size_t offset) noexcept -> Value {
    std::array<std::byte, sizeof(Value)> raw{};
    std::ranges::copy(bytes.subspan(offset, sizeof(Value)), raw.begin());
    return std::bit_cast<Value>(raw);
}

auto decode_corner_radius(const CFArrayRef array, const CFIndex index) noexcept -> std::optional<double> {
    const CFTypeRef entry = CFArrayGetValueAtIndex(array, index);
    if (entry == nullptr || CFGetTypeID(entry) != CFNumberGetTypeID()) {
        return std::nullopt;
    }
    double value = 0.0;
    return CFNumberGetValue(static_cast<CFNumberRef>(entry), kCFNumberDoubleType, &value) != 0 ? std::optional<double>{value} : std::nullopt;
}

}

extern "C" std::int32_t rasm_sls_main_connection_get() noexcept {
    return rasm::private_spi::contain(0, [] { return &rasm_raw_sls_main_connection_id != nullptr ? rasm_raw_sls_main_connection_id() : 0; });
}

extern "C" std::int32_t rasm_sls_connection_open(std::int32_t* const out_connection) noexcept {
    return rasm::private_spi::contain(static_cast<std::int32_t>(kCGErrorNotImplemented), [&] {
        *out_connection = 0;
        return &rasm_raw_sls_new_connection != nullptr ? rasm_raw_sls_new_connection(0, out_connection) : static_cast<std::int32_t>(kCGErrorNotImplemented);
    });
}

extern "C" std::int32_t rasm_sls_connection_release(const std::int32_t connection) noexcept {
    return rasm::private_spi::contain(static_cast<std::int32_t>(kCGErrorNotImplemented),
                                      [&] { return &rasm_raw_sls_release_connection != nullptr ? rasm_raw_sls_release_connection(connection) : static_cast<std::int32_t>(kCGErrorNotImplemented); });
}

extern "C" std::int32_t rasm_sls_connection_pid_version_get(const std::int32_t connection, std::int32_t* const out_pid, std::uint32_t* const out_version) noexcept {
    return rasm::private_spi::contain(static_cast<std::int32_t>(kCGErrorNotImplemented), [&] {
        *out_pid = 0;
        *out_version = 0U;
        return &rasm_raw_sls_connection_get_pid_and_version != nullptr ? rasm_raw_sls_connection_get_pid_and_version(connection, out_pid, out_version)
                                                                       : static_cast<std::int32_t>(kCGErrorNotImplemented);
    });
}

extern "C" rasm_sls_transaction _Nullable rasm_sls_transaction_create(const std::int32_t connection) noexcept {
    return rasm::private_spi::contain(nullptr, [&]->rasm_sls_transaction _Nullable { return &rasm_raw_sls_transaction_create != nullptr ? rasm_raw_sls_transaction_create(connection) : nullptr; });
}

extern "C" std::int32_t rasm_sls_transaction_commit(const rasm_sls_transaction transaction, const std::int32_t flags) noexcept {
    return rasm::private_spi::contain(static_cast<std::int32_t>(kCGErrorNotImplemented), [&] {
        return &rasm_raw_sls_transaction_commit != nullptr ? rasm_raw_sls_transaction_commit(transaction, flags) : static_cast<std::int32_t>(kCGErrorNotImplemented);
    });
}

extern "C" std::int32_t rasm_sls_transaction_window_alpha_set(const rasm_sls_transaction transaction, const std::uint32_t window_id, const float alpha) noexcept {
    return rasm::private_spi::contain(static_cast<std::int32_t>(kCGErrorNotImplemented), [&] {
        return &rasm_raw_sls_transaction_set_window_alpha != nullptr ? rasm_raw_sls_transaction_set_window_alpha(transaction, window_id, alpha) : static_cast<std::int32_t>(kCGErrorNotImplemented);
    });
}

extern "C" std::int32_t rasm_sls_transaction_window_transform_set(
    const rasm_sls_transaction transaction, const std::uint32_t window_id, const std::int32_t not_used, const std::int32_t flags, const CGAffineTransform* const transform) noexcept {
    return rasm::private_spi::contain(static_cast<std::int32_t>(kCGErrorNotImplemented), [&] {
        return &rasm_raw_sls_transaction_set_window_transform != nullptr ? rasm_raw_sls_transaction_set_window_transform(transaction, window_id, not_used, flags, transform)
                                                                         : static_cast<std::int32_t>(kCGErrorNotImplemented);
    });
}

extern "C" std::int32_t
rasm_sls_transaction_window_order_set(const rasm_sls_transaction transaction, const std::uint32_t window_id, const std::int32_t order, const std::uint32_t relative_window_id) noexcept {
    return rasm::private_spi::contain(static_cast<std::int32_t>(kCGErrorNotImplemented), [&] {
        return &rasm_raw_sls_transaction_order_window != nullptr ? rasm_raw_sls_transaction_order_window(transaction, window_id, order, relative_window_id)
                                                                 : static_cast<std::int32_t>(kCGErrorNotImplemented);
    });
}

extern "C" std::int32_t rasm_sls_event_port_get(const std::int32_t connection, std::uint32_t* const out_port) noexcept {
    return rasm::private_spi::contain(static_cast<std::int32_t>(kCGErrorNotImplemented), [&] {
        *out_port = 0U;
        return &rasm_raw_sls_get_event_port != nullptr ? rasm_raw_sls_get_event_port(connection, out_port) : static_cast<std::int32_t>(kCGErrorNotImplemented);
    });
}

extern "C" CGEventRef _Nullable rasm_sls_next_event_create(const std::int32_t connection) noexcept {
    return rasm::private_spi::contain(nullptr, [&]->CGEventRef _Nullable { return &rasm_raw_sl_event_create_next_event != nullptr ? rasm_raw_sl_event_create_next_event(connection) : nullptr; });
}

extern "C" std::int32_t
rasm_sls_connection_notify_register(const std::int32_t connection, const rasm_sls_connection_notify_callback callback, const std::uint32_t notification, void* const _Nullable context) noexcept {
    return rasm::private_spi::contain(static_cast<std::int32_t>(kCGErrorNotImplemented), [&] {
        return &rasm_raw_sls_register_connection_notify_proc != nullptr ? rasm_raw_sls_register_connection_notify_proc(connection, callback, notification, context)
                                                                        : static_cast<std::int32_t>(kCGErrorNotImplemented);
    });
}

extern "C" std::int32_t
rasm_sls_connection_notify_remove(const std::int32_t connection, const rasm_sls_connection_notify_callback callback, const std::uint32_t notification, void* const _Nullable context) noexcept {
    return rasm::private_spi::contain(static_cast<std::int32_t>(kCGErrorNotImplemented), [&] {
        return &rasm_raw_sls_remove_connection_notify_proc != nullptr ? rasm_raw_sls_remove_connection_notify_proc(connection, callback, notification, context)
                                                                      : static_cast<std::int32_t>(kCGErrorNotImplemented);
    });
}

extern "C" std::int32_t rasm_sls_window_notifications_request(const std::int32_t connection, const std::uint32_t* const window_ids, const std::size_t count) noexcept {
    return rasm::private_spi::contain(static_cast<std::int32_t>(kCGErrorNotImplemented), [&] {
        if (&rasm_raw_sls_request_notifications_for_windows == nullptr) {
            return static_cast<std::int32_t>(kCGErrorNotImplemented);
        }
        if (count > static_cast<std::size_t>(INT_MAX)) {
            return static_cast<std::int32_t>(kCGErrorIllegalArgument);
        }
        return rasm_raw_sls_request_notifications_for_windows(connection, window_ids, static_cast<std::int32_t>(count));
    });
}

extern "C" void rasm_sls_event_window_location_set(const CGEventRef event, const CGPoint location) noexcept {
    rasm::private_spi::contain([&] {
        if (&rasm_raw_sl_event_set_window_location != nullptr) {
            rasm_raw_sl_event_set_window_location(event, location);
        }
    });
}

extern "C" bool rasm_sls_event_authenticate(const CGEventRef event, const std::int32_t pid, const std::uint32_t version) noexcept {
    return rasm::private_spi::contain(false, [&] {
        if (&rasm_raw_sl_event_record_pointer == nullptr || &rasm_raw_sl_event_set_authentication_message == nullptr) {
            return false;
        }
        const Class cls = [SLSEventAuthenticationMessage class];
        if (cls == Nil || ![cls respondsToSelector:@selector(messageWithEventRecord:pid:version:)]) {
            return false;
        }
        const Rasm_sls_event_record* const record = rasm_raw_sl_event_record_pointer(event);
        if (record == nullptr) {
            return false;
        }
        SLSEventAuthenticationMessage* const message = [cls messageWithEventRecord:record pid:pid version:version];
        if (message == nil) {
            return false;
        }
        rasm_raw_sl_event_set_authentication_message(event, message);
        return true;
    });
}

extern "C" bool rasm_sls_space_notification_payload_decode(const void* const _Nullable data, const std::size_t length, rasm_sls_space_notification_payload* const out_payload) noexcept {
    return rasm::private_spi::contain(false, [&] {
        *out_payload = {};
        constexpr std::size_t k_wire_size{12U};
        const auto bytes = rasm::private_spi::bytes_of(data, length);
        if (bytes.size() < k_wire_size) {
            return false;
        }
        out_payload->space_id = decode_field<std::uint64_t>(bytes, 0U);
        out_payload->window_id = decode_field<std::uint32_t>(bytes, sizeof(std::uint64_t));
        out_payload->reserved = 0U;
        return true;
    });
}

extern "C" bool rasm_sls_process_notification_payload_decode(const void* const _Nullable data, const std::size_t length, rasm_sls_process_notification_payload* const out_payload) noexcept {
    return rasm::private_spi::contain(false, [&] {
        *out_payload = {};
        const auto bytes = rasm::private_spi::bytes_of(data, length);
        if (bytes.size() < sizeof(rasm_sls_process_notification_payload)) {
            return false;
        }
        *out_payload = decode_field<rasm_sls_process_notification_payload>(bytes, 0U);
        return true;
    });
}

extern "C" bool rasm_sls_uint32_notification_payload_decode(const void* const _Nullable data, const std::size_t length, std::uint32_t* const out_value) noexcept {
    return rasm::private_spi::contain(false, [&] {
        *out_value = 0U;
        const auto bytes = rasm::private_spi::bytes_of(data, length);
        if (bytes.size() < sizeof(std::uint32_t)) {
            return false;
        }
        *out_value = decode_field<std::uint32_t>(bytes, 0U);
        return true;
    });
}

extern "C" rasm_sls_window_query_result _Nullable rasm_sls_window_query_windows_create(const std::int32_t connection, const CFArrayRef window_ids, const std::uint64_t options) noexcept {
    return rasm::private_spi::contain(
        nullptr, [&]->rasm_sls_window_query_result _Nullable { return &rasm_raw_sls_window_query_windows != nullptr ? rasm_raw_sls_window_query_windows(connection, window_ids, options) : nullptr; });
}

extern "C" rasm_sls_window_iterator _Nullable rasm_sls_window_query_result_windows_copy(const rasm_sls_window_query_result result) noexcept {
    return rasm::private_spi::contain(
        nullptr, [&]->rasm_sls_window_iterator _Nullable { return &rasm_raw_sls_window_query_result_copy_windows != nullptr ? rasm_raw_sls_window_query_result_copy_windows(result) : nullptr; });
}

extern "C" bool rasm_sls_window_iterator_advance(const rasm_sls_window_iterator iterator) noexcept {
    return rasm::private_spi::contain(false, [&] { return &rasm_raw_sls_window_iterator_advance != nullptr ? rasm_raw_sls_window_iterator_advance(iterator) : false; });
}

extern "C" std::uint32_t rasm_sls_window_iterator_window_id_get(const rasm_sls_window_iterator iterator) noexcept {
    return rasm::private_spi::contain(0U, [&] { return &rasm_raw_sls_window_iterator_get_window_id != nullptr ? rasm_raw_sls_window_iterator_get_window_id(iterator) : 0U; });
}

extern "C" std::uint32_t rasm_sls_window_iterator_parent_id_get(const rasm_sls_window_iterator iterator) noexcept {
    return rasm::private_spi::contain(0U, [&] { return &rasm_raw_sls_window_iterator_get_parent_id != nullptr ? rasm_raw_sls_window_iterator_get_parent_id(iterator) : 0U; });
}

extern "C" std::int32_t rasm_sls_window_iterator_owner_pid_get(const rasm_sls_window_iterator iterator) noexcept {
    return rasm::private_spi::contain(0, [&] { return &rasm_raw_sls_window_iterator_get_pid != nullptr ? rasm_raw_sls_window_iterator_get_pid(iterator) : 0; });
}

extern "C" std::int32_t rasm_sls_window_iterator_level_get(const rasm_sls_window_iterator iterator) noexcept {
    return rasm::private_spi::contain(0, [&] { return &rasm_raw_sls_window_iterator_get_level != nullptr ? rasm_raw_sls_window_iterator_get_level(iterator) : 0; });
}

extern "C" CGRect rasm_sls_window_iterator_bounds_get(const rasm_sls_window_iterator iterator) noexcept {
    return rasm::private_spi::contain(CGRectZero, [&] { return &rasm_raw_sls_window_iterator_get_bounds != nullptr ? rasm_raw_sls_window_iterator_get_bounds(iterator) : CGRectZero; });
}

extern "C" std::int32_t rasm_sls_window_iterator_owner_connection_get(const rasm_sls_window_iterator iterator) noexcept {
    return rasm::private_spi::contain(0, [&] { return &rasm_raw_sls_window_iterator_get_owner != nullptr ? rasm_raw_sls_window_iterator_get_owner(iterator) : 0; });
}

extern "C" CFStringRef _Nullable rasm_sls_window_iterator_title_copy(const rasm_sls_window_iterator iterator) noexcept {
    return rasm::private_spi::contain(
        nullptr, [&]->CFStringRef _Nullable { return &rasm_raw_sls_window_iterator_copy_title != nullptr ? rasm_raw_sls_window_iterator_copy_title(iterator) : nullptr; });
}

extern "C" std::uint32_t rasm_sls_window_iterator_attributes_get(const rasm_sls_window_iterator iterator) noexcept {
    return rasm::private_spi::contain(0U, [&] { return &rasm_raw_sls_window_iterator_get_attributes != nullptr ? rasm_raw_sls_window_iterator_get_attributes(iterator) : 0U; });
}

extern "C" float rasm_sls_window_iterator_alpha_get(const rasm_sls_window_iterator iterator) noexcept {
    return rasm::private_spi::contain(0.0F, [&] { return &rasm_raw_sls_window_iterator_get_alpha != nullptr ? rasm_raw_sls_window_iterator_get_alpha(iterator) : 0.0F; });
}

extern "C" std::uint64_t rasm_sls_window_iterator_tags_get(const rasm_sls_window_iterator iterator) noexcept {
    return rasm::private_spi::contain(0ULL, [&] { return &rasm_raw_sls_window_iterator_get_tags != nullptr ? rasm_raw_sls_window_iterator_get_tags(iterator) : 0ULL; });
}

extern "C" bool rasm_sls_window_iterator_resolved_corner_radii_get(const rasm_sls_window_iterator iterator, rasm_sls_corner_radii* const out_radii) noexcept {
    return rasm::private_spi::contain(false, [&] {
        *out_radii = {};
        if (&rasm_raw_sls_window_iterator_get_resolved_corner_radii == nullptr) {
            return false;
        }
        const rasm::private_spi::Cf_ptr<CFArrayRef> array{rasm_raw_sls_window_iterator_get_resolved_corner_radii(iterator)};
        if (array == nullptr || CFArrayGetCount(array.get()) != 4) {
            return false;
        }
        const auto top_leading = decode_corner_radius(array.get(), 0);
        const auto top_trailing = decode_corner_radius(array.get(), 1);
        const auto bottom_trailing = decode_corner_radius(array.get(), 2);
        const auto bottom_leading = decode_corner_radius(array.get(), 3);
        if (!top_leading || !top_trailing || !bottom_trailing || !bottom_leading) {
            return false;
        }
        *out_radii = rasm_sls_corner_radii{
            .top_leading = *top_leading,
            .top_trailing = *top_trailing,
            .bottom_trailing = *bottom_trailing,
            .bottom_leading = *bottom_leading,
        };
        return true;
    });
}

extern "C" rasm_sls_space_iterator _Nullable rasm_sls_window_iterator_spaces_copy(const rasm_sls_window_iterator iterator) noexcept {
    return rasm::private_spi::contain(
        nullptr, [&]->rasm_sls_space_iterator _Nullable { return &rasm_raw_sls_window_iterator_copy_spaces != nullptr ? rasm_raw_sls_window_iterator_copy_spaces(iterator) : nullptr; });
}

extern "C" std::int32_t rasm_sls_window_and_owner_find(
    const std::int32_t connection, const CGPoint screen_point, CGPoint* const out_local_point, std::uint32_t* const out_window_id, std::int32_t* const out_owner_connection) noexcept {
    return rasm::private_spi::contain(static_cast<std::int32_t>(kCGErrorNotImplemented), [&] {
        *out_local_point = CGPointZero;
        *out_window_id = 0U;
        *out_owner_connection = 0;
        if (&rasm_raw_sls_find_window_and_owner == nullptr) {
            return static_cast<std::int32_t>(kCGErrorNotImplemented);
        }
        return rasm_raw_sls_find_window_and_owner(connection, 0, 1, 0, &screen_point, out_local_point, out_window_id, out_owner_connection);
    });
}

extern "C" std::int32_t rasm_sls_geometry_window_find(
    const std::int32_t connection, const CGPoint screen_point, CGPoint* const out_local_point, std::uint32_t* const out_window_id, std::int32_t* const _Nullable out_owner_connection) noexcept {
    return rasm::private_spi::contain(static_cast<std::int32_t>(kCGErrorNotImplemented), [&] {
        *out_local_point = CGPointZero;
        *out_window_id = 0U;
        if (out_owner_connection != nullptr) {
            *out_owner_connection = 0;
        }
        if (&rasm_raw_sls_find_window_by_geometry == nullptr) {
            return static_cast<std::int32_t>(kCGErrorNotImplemented);
        }
        return rasm_raw_sls_find_window_by_geometry(connection, 0, 1, 0, &screen_point, out_local_point, out_window_id, out_owner_connection);
    });
}

extern "C" std::int32_t rasm_sls_window_create(const std::int32_t connection, const CGRect bounds, const std::int32_t backing_type, std::uint32_t* const out_window_id) noexcept {
    return rasm::private_spi::contain(static_cast<std::int32_t>(kCGErrorNotImplemented), [&] {
        *out_window_id = 0U;
        if (&rasm_raw_cgs_new_region_with_rect == nullptr || &rasm_raw_sls_new_window == nullptr) {
            return static_cast<std::int32_t>(kCGErrorNotImplemented);
        }
        CFTypeRef raw_region = nullptr;
        const std::int32_t region_status = rasm_raw_cgs_new_region_with_rect(&bounds, &raw_region);
        const rasm::private_spi::Cf_ptr<CFTypeRef> region{raw_region};
        if (region_status != kCGErrorSuccess || region == nullptr) {
            return region_status == kCGErrorSuccess ? static_cast<std::int32_t>(kCGErrorFailure) : region_status;
        }
        return rasm_raw_sls_new_window(connection, backing_type, 0.0F, 0.0F, region.get(), out_window_id);
    });
}

extern "C" std::int32_t rasm_sls_window_release(const std::int32_t connection, const std::uint32_t window_id) noexcept {
    return rasm::private_spi::contain(static_cast<std::int32_t>(kCGErrorNotImplemented),
                                      [&] { return &rasm_raw_sls_release_window != nullptr ? rasm_raw_sls_release_window(connection, window_id) : static_cast<std::int32_t>(kCGErrorNotImplemented); });
}

extern "C" rasm_sls_managed_display_iterator _Nullable rasm_sls_managed_display_iterator_copy(const rasm_sls_window_query_result result) noexcept {
    return rasm::private_spi::contain(
        nullptr, [&]->rasm_sls_managed_display_iterator _Nullable {
            return &rasm_raw_sls_window_query_result_copy_managed_displays != nullptr ? rasm_raw_sls_window_query_result_copy_managed_displays(result) : nullptr;
        });
}

extern "C" bool rasm_sls_managed_display_iterator_advance(const rasm_sls_managed_display_iterator iterator) noexcept {
    return rasm::private_spi::contain(false, [&] { return &rasm_raw_sls_managed_display_iterator_advance != nullptr ? rasm_raw_sls_managed_display_iterator_advance(iterator) : false; });
}

extern "C" CFUUIDBytes rasm_sls_managed_display_iterator_uuid_bytes_get(const rasm_sls_managed_display_iterator iterator) noexcept {
    return rasm::private_spi::contain(
        CFUUIDBytes{}, [&] { return &rasm_raw_sls_managed_display_iterator_get_uuid_bytes != nullptr ? rasm_raw_sls_managed_display_iterator_get_uuid_bytes(iterator) : CFUUIDBytes{}; });
}

extern "C" rasm_sls_space_iterator _Nullable rasm_sls_managed_display_iterator_spaces_copy(const rasm_sls_managed_display_iterator iterator) noexcept {
    return rasm::private_spi::contain(
        nullptr, [&]->rasm_sls_space_iterator _Nullable {
            return &rasm_raw_sls_managed_display_iterator_copy_managed_spaces != nullptr ? rasm_raw_sls_managed_display_iterator_copy_managed_spaces(iterator) : nullptr;
        });
}

extern "C" bool rasm_sls_space_iterator_advance(const rasm_sls_space_iterator iterator) noexcept {
    return rasm::private_spi::contain(false, [&] { return &rasm_raw_sls_space_iterator_advance != nullptr ? rasm_raw_sls_space_iterator_advance(iterator) : false; });
}

extern "C" std::uint64_t rasm_sls_space_iterator_id_get(const rasm_sls_space_iterator iterator) noexcept {
    return rasm::private_spi::contain(0ULL, [&] { return &rasm_raw_sls_space_iterator_get_space_id != nullptr ? rasm_raw_sls_space_iterator_get_space_id(iterator) : 0ULL; });
}

extern "C" std::uint32_t rasm_sls_space_iterator_type_get(const rasm_sls_space_iterator iterator) noexcept {
    return rasm::private_spi::contain(0U, [&] { return &rasm_raw_sls_space_iterator_get_type != nullptr ? rasm_raw_sls_space_iterator_get_type(iterator) : 0U; });
}

extern "C" std::uint64_t rasm_sls_space_iterator_attributes_get(const rasm_sls_space_iterator iterator) noexcept {
    return rasm::private_spi::contain(0ULL, [&] { return &rasm_raw_sls_space_iterator_get_attributes != nullptr ? rasm_raw_sls_space_iterator_get_attributes(iterator) : 0ULL; });
}

extern "C" std::int32_t rasm_sls_cursor_seed_get() noexcept {
    return rasm::private_spi::contain(0, [] { return &rasm_raw_sls_current_cursor_seed != nullptr ? rasm_raw_sls_current_cursor_seed() : 0; });
}

extern "C" std::int32_t rasm_sls_cursor_location_get(const std::int32_t connection, CGPoint* const out_location) noexcept {
    return rasm::private_spi::contain(static_cast<std::int32_t>(kCGErrorNotImplemented), [&] {
        *out_location = CGPointZero;
        return &rasm_raw_sls_get_current_cursor_location != nullptr ? rasm_raw_sls_get_current_cursor_location(connection, out_location) : static_cast<std::int32_t>(kCGErrorNotImplemented);
    });
}

extern "C" std::int32_t rasm_sls_cursor_warp(const std::int32_t connection, const CGPoint location) noexcept {
    return rasm::private_spi::contain(static_cast<std::int32_t>(kCGErrorNotImplemented), [&] {
        return &rasm_raw_sls_warp_cursor_position != nullptr ? rasm_raw_sls_warp_cursor_position(connection, location) : static_cast<std::int32_t>(kCGErrorNotImplemented);
    });
}

extern "C" std::int32_t rasm_sls_cursor_scale_get(const std::int32_t connection, float* const out_scale) noexcept {
    return rasm::private_spi::contain(static_cast<std::int32_t>(kCGErrorNotImplemented), [&] {
        *out_scale = 1.0F;
        return &rasm_raw_sls_get_cursor_scale != nullptr ? rasm_raw_sls_get_cursor_scale(connection, out_scale) : static_cast<std::int32_t>(kCGErrorNotImplemented);
    });
}

extern "C" const char* _Nullable rasm_sls_system_cursor_name_get(const std::int32_t cursor) noexcept {
    return rasm::private_spi::contain(std::optional<std::string_view>{},
                                      [&] -> std::optional<std::string_view> {
                                          const char* const name = &rasm_raw_sls_cursor_name_for_system_cursor != nullptr ? rasm_raw_sls_cursor_name_for_system_cursor(cursor) : nullptr;
                                          return name != nullptr ? std::optional<std::string_view>{name} : std::nullopt;
                                      })
        .transform(&std::string_view::data)
        .value_or(nullptr);
}

extern "C" std::int32_t rasm_sls_global_cursor_data_size_get(const std::int32_t connection, std::int32_t* const out_length) noexcept {
    return rasm::private_spi::contain(static_cast<std::int32_t>(kCGErrorNotImplemented), [&] {
        *out_length = 0;
        return &rasm_raw_sls_get_global_cursor_data_size != nullptr ? rasm_raw_sls_get_global_cursor_data_size(connection, out_length) : static_cast<std::int32_t>(kCGErrorNotImplemented);
    });
}

extern "C" std::int32_t rasm_sls_global_cursor_data_read(const std::int32_t connection, void* const _Nullable data, std::int32_t* const length, rasm_sls_cursor_image_info* const out_info) noexcept {
    return rasm::private_spi::contain(static_cast<std::int32_t>(kCGErrorNotImplemented), [&] {
        *out_info = {};
        if (&rasm_raw_sls_get_global_cursor_data == nullptr) {
            return static_cast<std::int32_t>(kCGErrorNotImplemented);
        }
        const std::int32_t status =
            rasm_raw_sls_get_global_cursor_data(connection, data, length, &out_info->row_bytes, &out_info->bounds, &out_info->hot_spot, &out_info->depth, &out_info->components, &out_info->bits);
        if (status == kCGErrorSuccess) {
            out_info->length = *length;
        }
        return status;
    });
}

extern "C" std::int32_t rasm_sls_system_cursor_data_size_get(const std::int32_t connection, const std::int32_t cursor, std::int32_t* const out_length) noexcept {
    return rasm::private_spi::contain(static_cast<std::int32_t>(kCGErrorNotImplemented), [&] {
        *out_length = 0;
        return &rasm_raw_sls_get_system_defined_cursor_data_size != nullptr ? rasm_raw_sls_get_system_defined_cursor_data_size(connection, cursor, out_length)
                                                                            : static_cast<std::int32_t>(kCGErrorNotImplemented);
    });
}

extern "C" std::int32_t rasm_sls_system_cursor_data_read(
    const std::int32_t connection, const std::int32_t cursor, void* const _Nullable data, std::int32_t* const length, rasm_sls_cursor_image_info* const out_info) noexcept {
    return rasm::private_spi::contain(static_cast<std::int32_t>(kCGErrorNotImplemented), [&] {
        *out_info = {};
        if (&rasm_raw_sls_get_system_defined_cursor_data == nullptr) {
            return static_cast<std::int32_t>(kCGErrorNotImplemented);
        }
        const std::int32_t status = rasm_raw_sls_get_system_defined_cursor_data(
            connection, cursor, data, length, &out_info->row_bytes, &out_info->bounds, &out_info->hot_spot, &out_info->depth, &out_info->components, &out_info->bits);
        if (status == kCGErrorSuccess) {
            out_info->length = *length;
        }
        return status;
    });
}

extern "C" std::int32_t rasm_sls_core_cursor_data_size_get(const std::int32_t connection, const std::int32_t cursor, std::int32_t* const out_length) noexcept {
    return rasm::private_spi::contain(static_cast<std::int32_t>(kCGErrorNotImplemented), [&] {
        *out_length = 0;
        return &rasm_raw_core_cursor_get_data_size != nullptr ? rasm_raw_core_cursor_get_data_size(connection, cursor, out_length) : static_cast<std::int32_t>(kCGErrorNotImplemented);
    });
}

extern "C" std::int32_t
rasm_sls_core_cursor_data_read(const std::int32_t connection, const std::int32_t cursor, void* const _Nullable data, std::int32_t* const length, rasm_sls_cursor_image_info* const out_info) noexcept {
    return rasm::private_spi::contain(static_cast<std::int32_t>(kCGErrorNotImplemented), [&] {
        *out_info = {};
        if (&rasm_raw_core_cursor_get_data == nullptr) {
            return static_cast<std::int32_t>(kCGErrorNotImplemented);
        }
        CGSize size{};
        const std::int32_t status = rasm_raw_core_cursor_get_data(
            connection, cursor, data, length, &out_info->row_bytes, &size, &out_info->hot_spot, &out_info->depth, &out_info->components, &out_info->bits, &out_info->frames, &out_info->duration);
        if (status == kCGErrorSuccess) {
            out_info->bounds = CGRect{.origin = CGPointZero, .size = size};
            out_info->length = *length;
        }
        return status;
    });
}

extern "C" bool rasm_sls_cursor_core_type_get(const CFTypeRef cursor, std::int32_t* const out_type) noexcept {
    return rasm::private_spi::contain(false, [&] {
        *out_type = 0;
        NSCursor* const ns_cursor = rasm::private_spi::objc_cast((__bridge NSObject*)cursor, [NSCursor class]);
        if (ns_cursor == nil || ![ns_cursor respondsToSelector:@selector(_coreCursorType)]) {
            return false;
        }
        const NSInteger raw_type = [ns_cursor _coreCursorType];
        if (raw_type < INT32_MIN || raw_type > INT32_MAX) {
            return false;
        }
        *out_type = static_cast<std::int32_t>(raw_type);
        return true;
    });
}
