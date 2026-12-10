#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include "sky_light_connection.h"

#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFCGTypes.h>
#include <CoreGraphics/CGError.h>
#include <CoreGraphics/CGEventTypes.h>
#import <Foundation/NSObject.h>

#include <algorithm>
#include <array>
#include <bit>
#include <climits>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <span>
#include <type_traits>
#include <utility>

#include "boundary.hpp"

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

struct Rasm_sls_event_record;

static_assert(sizeof(rasm_sls_connection) == 4U);
static_assert(alignof(rasm_sls_connection) == 4U);
static_assert(sizeof(rasm_sls_window) == 8U);
static_assert(alignof(rasm_sls_window) == 4U);
static_assert(sizeof(rasm_corner_radii) == 32U);
static_assert(alignof(rasm_corner_radii) == 8U);
static_assert(sizeof(rasm_sls_space_notification_payload) == 16U);
static_assert(offsetof(rasm_sls_space_notification_payload, space_id) == 0U);
static_assert(offsetof(rasm_sls_space_notification_payload, window_id) == 8U);
static_assert(sizeof(rasm_sls_process_notification_payload) == 16U);
static_assert(offsetof(rasm_sls_process_notification_payload, pid) == 12U);
static_assert(std::is_trivially_copyable_v<rasm_sls_connection>);
static_assert(std::is_trivially_copyable_v<rasm_sls_window>);
static_assert(std::is_trivially_copyable_v<rasm_corner_radii>);

}

__attribute__((objc_runtime_visible))
@interface SLSEventAuthenticationMessage : NSObject
+ (nullable instancetype)messageWithEventRecord:(const Rasm_sls_event_record*)record pid:(std::int32_t)pid version:(std::uint32_t)version;
@end

// --- [CONSTANTS] -----------------------------------------------------------------------

extern "C" {

[[gnu::nothrow]] std::int32_t rasm_raw_sls_main_connection_id() __asm__("_SLSMainConnectionID") __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_sls_new_connection(std::int32_t zero, std::int32_t* connection) __asm__("_SLSNewConnection") __attribute__((weak_import));
[[gnu::nothrow]] void rasm_raw_sls_release_connection(std::int32_t connection) __asm__("_SLSReleaseConnection") __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_sls_connection_get_pid_and_version(std::int32_t connection, std::int32_t* pid, std::uint32_t* version) __asm__("_SLSConnectionGetPIDAndVersion")
    __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_cgs_new_region_with_rect(const CGRect* rect, CFTypeRef _Nullable CF_RETURNS_RETAINED* _Nonnull out_region) __asm__("_CGSNewRegionWithRect")
    __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t
rasm_raw_sls_new_window(std::int32_t connection, std::int32_t backing_type, float pos_x, float pos_y, CFTypeRef region, std::uint32_t* out_window_id) __asm__("_SLSNewWindow")
    __attribute__((weak_import));
[[gnu::nothrow]] void rasm_raw_sls_release_window(std::int32_t connection, std::uint32_t window_id) __asm__("_SLSReleaseWindow") __attribute__((weak_import));

[[gnu::nothrow]] rasm_sls_transaction _Nullable rasm_raw_sls_transaction_create(std::int32_t connection) CF_RETURNS_RETAINED __asm__("_SLSTransactionCreate") __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_sls_transaction_commit(rasm_sls_transaction transaction, std::int32_t synchronous) __asm__("_SLSTransactionCommit") __attribute__((weak_import));
[[gnu::nothrow]] void rasm_raw_sls_transaction_set_window_alpha(rasm_sls_transaction transaction, std::uint32_t window_id, float alpha) __asm__("_SLSTransactionSetWindowAlpha")
    __attribute__((weak_import));
[[gnu::nothrow]] void rasm_raw_sls_transaction_set_window_transform(rasm_sls_transaction transaction,
                                                                    std::uint32_t window_id,
                                                                    std::int32_t not_used,
                                                                    std::int32_t flags,
                                                                    const CGAffineTransform* transform) __asm__("_SLSTransactionSetWindowTransform") __attribute__((weak_import));
[[gnu::nothrow]] void rasm_raw_sls_transaction_order_window(rasm_sls_transaction transaction, std::uint32_t window_id, std::int32_t mode, std::uint32_t relative_window_id)
    __asm__("_SLSTransactionOrderWindow") __attribute__((weak_import));
[[gnu::nothrow]] void rasm_raw_sls_transaction_set_window_shape(rasm_sls_transaction transaction, std::uint32_t window_id, CFTypeRef region) __asm__("_SLSTransactionSetWindowShape")
    __attribute__((weak_import));
[[gnu::nothrow]] void rasm_raw_sls_transaction_set_window_corner_radius(rasm_sls_transaction transaction, std::uint32_t window_id, double radius) __asm__("_SLSTransactionSetWindowCornerRadius")
    __attribute__((weak_import));
[[gnu::nothrow]] void rasm_raw_sls_transaction_set_window_level(rasm_sls_transaction transaction, std::uint32_t window_id, std::int32_t level) __asm__("_SLSTransactionSetWindowLevel")
    __attribute__((weak_import));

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

}

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

template <typename Value>
auto decode_field(const std::span<const std::byte> bytes, const std::size_t offset) noexcept -> Value {
    std::array<std::byte, sizeof(Value)> raw{};
    std::ranges::copy(bytes.subspan(offset, sizeof(Value)), raw.begin());
    return std::bit_cast<Value>(raw);
}

template <typename Value>
auto decode_exact(const std::span<const std::byte> bytes, Value& out) noexcept -> bool {
    out = {};
    if (bytes.size() < sizeof(Value)) {
        return false;
    }
    out = decode_field<Value>(bytes, 0U);
    return true;
}

auto make_region(const CGRect bounds) noexcept -> std::expected<rasm::private_spi::Cf_ptr<CFTypeRef>, std::int32_t> {
    if (&rasm_raw_cgs_new_region_with_rect == nullptr) {
        return std::unexpected{static_cast<std::int32_t>(kCGErrorNotImplemented)};
    }
    CFTypeRef raw_region = nullptr;
    const std::int32_t status = rasm_raw_cgs_new_region_with_rect(&bounds, &raw_region);
    rasm::private_spi::Cf_ptr<CFTypeRef> region{raw_region};
    if (status != kCGErrorSuccess || region == nullptr) {
        return std::unexpected{status == kCGErrorSuccess ? static_cast<std::int32_t>(kCGErrorFailure) : status};
    }
    return region;
}

template <auto* Symbol, typename... Args>
auto invoke_transaction_step(Args&&... args) noexcept -> std::int32_t {
    if (Symbol == nullptr) {
        return static_cast<std::int32_t>(kCGErrorNotImplemented);
    }
    return rasm::private_spi::contain(static_cast<std::int32_t>(kCGErrorFailure), [&] {
        Symbol(std::forward<Args>(args)...);
        return static_cast<std::int32_t>(kCGErrorSuccess);
    });
}

}

// --- [CONNECTIONS]

extern "C" std::int32_t rasm_sls_main_connection_get() noexcept { return rasm::private_spi::invoke_weak<&rasm_raw_sls_main_connection_id>(0); }

extern "C" std::int32_t rasm_sls_connection_open(rasm_sls_connection* const out_connection) noexcept {
    *out_connection = {};
    std::int32_t connection_id = 0;
    const std::int32_t status = rasm::private_spi::invoke_weak<&rasm_raw_sls_new_connection>(static_cast<std::int32_t>(kCGErrorNotImplemented), 0, &connection_id);
    if (status == kCGErrorSuccess && connection_id != 0) {
        *out_connection = rasm_sls_connection{.connection_id = connection_id};
    }
    return status;
}

extern "C" void rasm_sls_connection_destroy(const rasm_sls_connection connection) noexcept {
    if (connection.connection_id != 0) {
        rasm::private_spi::invoke_weak<&rasm_raw_sls_release_connection>(connection.connection_id);
    }
}

extern "C" std::int32_t rasm_sls_connection_pid_version_get(const std::int32_t connection, std::int32_t* const out_pid, std::uint32_t* const out_version) noexcept {
    *out_pid = 0;
    *out_version = 0U;
    return rasm::private_spi::invoke_weak<&rasm_raw_sls_connection_get_pid_and_version>(static_cast<std::int32_t>(kCGErrorNotImplemented), connection, out_pid, out_version);
}

extern "C" std::int32_t rasm_sls_window_create(const std::int32_t connection, const CGRect bounds, const std::int32_t backing_type, rasm_sls_window* const out_window) noexcept {
    return rasm::private_spi::contain(static_cast<std::int32_t>(kCGErrorNotImplemented), [&] {
        *out_window = {};
        if (&rasm_raw_sls_new_window == nullptr) {
            return static_cast<std::int32_t>(kCGErrorNotImplemented);
        }
        return make_region(bounds)
            .and_then([&](const rasm::private_spi::Cf_ptr<CFTypeRef>& region) -> std::expected<void, std::int32_t> {
                std::uint32_t window_id = 0U;
                const std::int32_t status = rasm_raw_sls_new_window(connection, backing_type, 0.0F, 0.0F, region.get(), &window_id);
                if (status != kCGErrorSuccess) {
                    return std::unexpected{status};
                }
                if (window_id == 0U) {
                    return std::unexpected{static_cast<std::int32_t>(kCGErrorFailure)};
                }
                *out_window = rasm_sls_window{.connection_id = connection, .window_id = window_id};
                return {};
            })
            .error_or(static_cast<std::int32_t>(kCGErrorSuccess));
    });
}

extern "C" void rasm_sls_window_destroy(const rasm_sls_window window) noexcept {
    if (window.connection_id != 0 && window.window_id != 0U) {
        rasm::private_spi::invoke_weak<&rasm_raw_sls_release_window>(window.connection_id, window.window_id);
    }
}

// --- [TRANSACTIONS]

extern "C" rasm_sls_transaction _Nullable rasm_sls_transaction_create(const std::int32_t connection) noexcept {
    return rasm::private_spi::invoke_weak<&rasm_raw_sls_transaction_create>(nullptr, connection);
}

extern "C" std::int32_t rasm_sls_transaction_commit(const rasm_sls_transaction transaction, const bool synchronous) noexcept {
    return rasm::private_spi::invoke_weak<&rasm_raw_sls_transaction_commit>(static_cast<std::int32_t>(kCGErrorNotImplemented), transaction, synchronous ? 1 : 0);
}

extern "C" std::int32_t rasm_sls_transaction_window_alpha_set(const rasm_sls_transaction transaction, const float alpha, const std::uint32_t window_id) noexcept {
    return invoke_transaction_step<&rasm_raw_sls_transaction_set_window_alpha>(transaction, window_id, alpha);
}

extern "C" std::int32_t
rasm_sls_transaction_window_transform_set(const rasm_sls_transaction transaction, const CGAffineTransform transform, const std::uint32_t window_id, const std::int32_t flags) noexcept {
    return invoke_transaction_step<&rasm_raw_sls_transaction_set_window_transform>(transaction, window_id, 0, flags, &transform);
}

extern "C" std::int32_t
rasm_sls_transaction_window_order_set(const rasm_sls_transaction transaction, const std::uint32_t window_id, const std::int32_t mode, const std::uint32_t relative_window_id) noexcept {
    return invoke_transaction_step<&rasm_raw_sls_transaction_order_window>(transaction, window_id, mode, relative_window_id);
}

extern "C" std::int32_t rasm_sls_transaction_window_shape_set(const rasm_sls_transaction transaction, const CGRect bounds, const std::uint32_t window_id) noexcept {
    return rasm::private_spi::contain(static_cast<std::int32_t>(kCGErrorNotImplemented), [&] {
        if (&rasm_raw_sls_transaction_set_window_shape == nullptr) {
            return static_cast<std::int32_t>(kCGErrorNotImplemented);
        }
        return make_region(bounds)
            .transform([&](const rasm::private_spi::Cf_ptr<CFTypeRef>& region) { rasm_raw_sls_transaction_set_window_shape(transaction, window_id, region.get()); })
            .error_or(static_cast<std::int32_t>(kCGErrorSuccess));
    });
}

extern "C" std::int32_t rasm_sls_transaction_window_corner_radius_set(const rasm_sls_transaction transaction, const double radius, const std::uint32_t window_id) noexcept {
    return invoke_transaction_step<&rasm_raw_sls_transaction_set_window_corner_radius>(transaction, window_id, radius);
}

extern "C" std::int32_t rasm_sls_transaction_window_level_set(const rasm_sls_transaction transaction, const std::int32_t level, const std::uint32_t window_id) noexcept {
    return invoke_transaction_step<&rasm_raw_sls_transaction_set_window_level>(transaction, window_id, level);
}

// --- [EVENTS]

extern "C" std::int32_t
rasm_sls_connection_notify_register(const std::int32_t connection, const rasm_sls_connection_notify_callback callback, const std::uint32_t notification, void* const _Nullable context) noexcept {
    return rasm::private_spi::invoke_weak<&rasm_raw_sls_register_connection_notify_proc>(static_cast<std::int32_t>(kCGErrorNotImplemented), connection, callback, notification, context);
}

extern "C" std::int32_t
rasm_sls_connection_notify_remove(const std::int32_t connection, const rasm_sls_connection_notify_callback callback, const std::uint32_t notification, void* const _Nullable context) noexcept {
    return rasm::private_spi::invoke_weak<&rasm_raw_sls_remove_connection_notify_proc>(static_cast<std::int32_t>(kCGErrorNotImplemented), connection, callback, notification, context);
}

extern "C" std::int32_t rasm_sls_window_notifications_request(const std::int32_t connection, const std::uint32_t* const window_ids, const std::size_t count) noexcept {
    if (count > static_cast<std::size_t>(INT_MAX)) {
        return static_cast<std::int32_t>(kCGErrorIllegalArgument);
    }
    return rasm::private_spi::invoke_weak<&rasm_raw_sls_request_notifications_for_windows>(
        static_cast<std::int32_t>(kCGErrorNotImplemented), connection, window_ids, static_cast<std::int32_t>(count));
}

extern "C" void rasm_sls_event_window_location_set(const CGEventRef event, const CGPoint location) noexcept {
    rasm::private_spi::invoke_weak<&rasm_raw_sl_event_set_window_location>(event, location);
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
}

extern "C" bool rasm_sls_process_notification_payload_decode(const void* const _Nullable data, const std::size_t length, rasm_sls_process_notification_payload* const out_payload) noexcept {
    return decode_exact(rasm::private_spi::bytes_of(data, length), *out_payload);
}

extern "C" bool rasm_sls_uint32_notification_payload_decode(const void* const _Nullable data, const std::size_t length, std::uint32_t* const out_value) noexcept {
    return decode_exact(rasm::private_spi::bytes_of(data, length), *out_value);
}
