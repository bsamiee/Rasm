#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include "sky_light_processes.h"

#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFCGTypes.h>
#include <CoreFoundation/CFString.h>
#include <CoreGraphics/CGError.h>
#include <CoreGraphics/CGEventTypes.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cstdint>
#include <expected>
#include <span>

#include "boundary.hpp"

// --- [MODELS] --------------------------------------------------------------------------

namespace {

struct Rasm_psn {
    std::uint32_t high;
    std::uint32_t low;
};

static_assert(sizeof(Rasm_psn) == 8U);
static_assert(alignof(Rasm_psn) == 4U);

struct Rasm_sls_event_record;

}

// --- [OPERATIONS] ----------------------------------------------------------------------

extern "C" {

[[gnu::nothrow]] bool rasm_raw_slps_find_process_by_pid(std::int32_t pid, Rasm_psn* psn) __asm__("_SLPSFindProcessByPID") __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_slps_get_front_process(Rasm_psn* psn) __asm__("_SLPSGetFrontProcess") __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_slps_set_front_process_with_options(const Rasm_psn* psn, std::uint32_t window_id, std::uint32_t options) __asm__("__SLPSSetFrontProcessWithOptions")
    __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_slps_get_key_focus_process(Rasm_psn* psn, std::uint8_t* flag) __asm__("_SLPSGetKeyFocusProcess") __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_slps_add_to_permitted_front_psn_list(const Rasm_psn* psn) __asm__("_SLPSAddToPermittedFrontPSNList") __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_slps_remove_from_permitted_front_psn_list(const Rasm_psn* psn) __asm__("_SLPSRemoveFromPermittedFrontPSNList") __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_sls_get_connection_id_for_psn(std::int32_t connection, const Rasm_psn* psn, std::int32_t* owner_connection) __asm__("_SLSGetConnectionIDForPSN")
    __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_slps_post_event_record_to(const Rasm_psn* psn, const void* record) __asm__("_SLPSPostEventRecordTo") __attribute__((weak_import));
[[gnu::nothrow]] const Rasm_sls_event_record* _Nullable rasm_raw_sl_event_record_pointer(CGEventRef event) __asm__("_SLEventRecordPointer") __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t
rasm_raw_sls_event_app_unresponsive_status(std::int32_t connection, const Rasm_psn* psn, double* _Nullable seconds, std::uint32_t* _Nullable flags) __asm__("_SLSEventAppUnresponsiveStatus")
    __attribute__((weak_import));
[[gnu::nothrow]] bool rasm_raw_cgs_is_symbolic_hot_key_enabled(std::uint32_t hot_key) __asm__("_CGSIsSymbolicHotKeyEnabled") __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_cgs_set_symbolic_hot_key_enabled(std::uint32_t hot_key, bool enabled) __asm__("_CGSSetSymbolicHotKeyEnabled") __attribute__((weak_import));
}

namespace {

auto to_psn(const std::uint64_t psn) noexcept -> Rasm_psn {
    return Rasm_psn{
        .high = static_cast<std::uint32_t>(psn >> 32U),
        .low = static_cast<std::uint32_t>(psn & 0xFFFFFFFFU),
    };
}

auto from_psn(const Rasm_psn psn) noexcept -> std::uint64_t { return (static_cast<std::uint64_t>(psn.high) << 32U) | static_cast<std::uint64_t>(psn.low); }

auto check_status(const std::int32_t status) noexcept -> std::expected<void, std::int32_t> { return status == kCGErrorSuccess ? std::expected<void, std::int32_t>{} : std::unexpected{status}; }

auto set_front_process(const Rasm_psn& raw, const std::uint32_t window_id, const std::uint32_t options) noexcept -> std::int32_t {
    return &rasm_raw_slps_set_front_process_with_options != nullptr ? rasm_raw_slps_set_front_process_with_options(&raw, window_id, options) : static_cast<std::int32_t>(kCGErrorNotImplemented);
}

auto post_raw_event_record(const Rasm_psn& raw, const std::span<const std::uint8_t, 0x100U> record) noexcept -> std::int32_t {
    return &rasm_raw_slps_post_event_record_to != nullptr ? rasm_raw_slps_post_event_record_to(&raw, record.data()) : static_cast<std::int32_t>(kCGErrorNotImplemented);
}

auto make_key_window_record(const std::uint32_t window_id, const std::uint8_t event_kind) noexcept -> std::array<std::uint8_t, 0x100U> {
    std::array<std::uint8_t, 0x100U> record{};
    record[0x04U] = 0xF8U;
    record[0x08U] = event_kind;
    record[0x3AU] = 0x10U;
    const std::span<std::uint8_t, 0x100U> view{record};
    std::ranges::copy(std::bit_cast<std::array<std::uint8_t, sizeof(CGPoint)>>(CGPoint{.x = 300000.0, .y = 300000.0}), view.subspan<0x20U, sizeof(CGPoint)>().begin());
    std::ranges::copy(std::bit_cast<std::array<std::uint8_t, sizeof(std::uint32_t)>>(window_id), view.subspan<0x3CU, sizeof(std::uint32_t)>().begin());
    return record;
}

auto make_handoff_record() noexcept -> std::array<std::uint8_t, 0x100U> {
    std::array<std::uint8_t, 0x100U> record{};
    record[0x04U] = 0xF8U;
    record[0x08U] = 0x0DU;
    record[0x8AU] = 0x01U;
    return record;
}

}

extern "C" bool rasm_sls_pid_psn_get(const std::int32_t pid, std::uint64_t* const out_psn) noexcept {
    return rasm::private_spi::contain(false, [&] {
        *out_psn = 0ULL;
        if (&rasm_raw_slps_find_process_by_pid == nullptr) {
            return false;
        }
        Rasm_psn psn{};
        if (!rasm_raw_slps_find_process_by_pid(pid, &psn)) {
            return false;
        }
        *out_psn = from_psn(psn);
        return true;
    });
}

extern "C" std::int32_t rasm_sls_front_psn_get(std::uint64_t* const out_psn) noexcept {
    return rasm::private_spi::contain(static_cast<std::int32_t>(kCGErrorNotImplemented), [&] {
        *out_psn = 0ULL;
        if (&rasm_raw_slps_get_front_process == nullptr) {
            return static_cast<std::int32_t>(kCGErrorNotImplemented);
        }
        Rasm_psn psn{};
        const std::int32_t status = rasm_raw_slps_get_front_process(&psn);
        if (status == kCGErrorSuccess) {
            *out_psn = from_psn(psn);
        }
        return status;
    });
}

extern "C" std::int32_t rasm_sls_front_process_set(const std::uint64_t psn, const std::uint32_t window_id, const std::uint32_t options) noexcept {
    return rasm::private_spi::contain(static_cast<std::int32_t>(kCGErrorNotImplemented), [&] {
        const Rasm_psn raw = to_psn(psn);
        return set_front_process(raw, window_id, options);
    });
}

extern "C" std::int32_t rasm_sls_key_focus_psn_get(std::uint64_t* const out_psn, std::uint8_t* const out_flag) noexcept {
    return rasm::private_spi::contain(static_cast<std::int32_t>(kCGErrorNotImplemented), [&] {
        *out_psn = 0ULL;
        *out_flag = 0U;
        if (&rasm_raw_slps_get_key_focus_process == nullptr) {
            return static_cast<std::int32_t>(kCGErrorNotImplemented);
        }
        Rasm_psn psn{};
        const std::int32_t status = rasm_raw_slps_get_key_focus_process(&psn, out_flag);
        if (status == kCGErrorSuccess) {
            *out_psn = from_psn(psn);
        }
        return status;
    });
}

extern "C" std::int32_t rasm_sls_front_psn_add(const std::uint64_t psn) noexcept {
    return rasm::private_spi::contain(static_cast<std::int32_t>(kCGErrorNotImplemented), [&] {
        const Rasm_psn raw = to_psn(psn);
        return &rasm_raw_slps_add_to_permitted_front_psn_list != nullptr ? rasm_raw_slps_add_to_permitted_front_psn_list(&raw) : static_cast<std::int32_t>(kCGErrorNotImplemented);
    });
}

extern "C" std::int32_t rasm_sls_front_psn_remove(const std::uint64_t psn) noexcept {
    return rasm::private_spi::contain(static_cast<std::int32_t>(kCGErrorNotImplemented), [&] {
        const Rasm_psn raw = to_psn(psn);
        return &rasm_raw_slps_remove_from_permitted_front_psn_list != nullptr ? rasm_raw_slps_remove_from_permitted_front_psn_list(&raw) : static_cast<std::int32_t>(kCGErrorNotImplemented);
    });
}

extern "C" std::int32_t rasm_sls_connection_id_for_psn_get(const std::int32_t connection, const std::uint64_t psn, std::int32_t* const out_owner_connection) noexcept {
    return rasm::private_spi::contain(static_cast<std::int32_t>(kCGErrorNotImplemented), [&] {
        *out_owner_connection = 0;
        const Rasm_psn raw = to_psn(psn);
        return &rasm_raw_sls_get_connection_id_for_psn != nullptr ? rasm_raw_sls_get_connection_id_for_psn(connection, &raw, out_owner_connection) : static_cast<std::int32_t>(kCGErrorNotImplemented);
    });
}

extern "C" std::int32_t rasm_sls_cg_event_record_post(const std::uint64_t psn, const CGEventRef event) noexcept {
    return rasm::private_spi::contain(static_cast<std::int32_t>(kCGErrorNotImplemented), [&] {
        if (&rasm_raw_slps_post_event_record_to == nullptr || &rasm_raw_sl_event_record_pointer == nullptr) {
            return static_cast<std::int32_t>(kCGErrorNotImplemented);
        }
        const Rasm_sls_event_record* const record = rasm_raw_sl_event_record_pointer(event);
        if (record == nullptr) {
            return static_cast<std::int32_t>(kCGErrorIllegalArgument);
        }
        const Rasm_psn raw = to_psn(psn);
        return rasm_raw_slps_post_event_record_to(&raw, record);
    });
}

extern "C" std::int32_t
rasm_sls_app_unresponsive_status_get(const std::int32_t connection, const std::uint64_t psn, double* const _Nullable out_seconds, std::uint32_t* const _Nullable out_flags) noexcept {
    return rasm::private_spi::contain(static_cast<std::int32_t>(kCGErrorNotImplemented), [&] {
        const Rasm_psn raw = to_psn(psn);
        return &rasm_raw_sls_event_app_unresponsive_status != nullptr ? rasm_raw_sls_event_app_unresponsive_status(connection, &raw, out_seconds, out_flags)
                                                                      : static_cast<std::int32_t>(kCGErrorNotImplemented);
    });
}

extern "C" std::int32_t rasm_sls_focus_handoff_post(const std::uint64_t psn) noexcept {
    return rasm::private_spi::contain(static_cast<std::int32_t>(kCGErrorNotImplemented), [&] {
        const Rasm_psn raw = to_psn(psn);
        const auto record = make_handoff_record();
        return post_raw_event_record(raw, record);
    });
}

extern "C" std::int32_t rasm_sls_focus_key_window_post(const std::uint64_t psn, const std::uint32_t window_id, const std::uint32_t front_options) noexcept {
    return rasm::private_spi::contain(static_cast<std::int32_t>(kCGErrorNotImplemented), [&] {
        if (&rasm_raw_slps_set_front_process_with_options == nullptr || &rasm_raw_slps_post_event_record_to == nullptr) {
            return static_cast<std::int32_t>(kCGErrorNotImplemented);
        }
        const Rasm_psn raw = to_psn(psn);
        const auto post_step = [&](const std::uint8_t event_kind) noexcept {
            const auto record = make_key_window_record(window_id, event_kind);
            return check_status(post_raw_event_record(raw, record));
        };
        return check_status(set_front_process(raw, window_id, front_options))
            .and_then([&] { return post_step(0x01U); })
            .and_then([&] { return post_step(0x02U); })
            .error_or(static_cast<std::int32_t>(kCGErrorSuccess));
    });
}

extern "C" CFStringRef rasm_sls_app_psn_high_key_get() noexcept { return CFSTR("NSApplicationProcessSerialNumberHigh"); }

extern "C" CFStringRef rasm_sls_app_psn_low_key_get() noexcept { return CFSTR("NSApplicationProcessSerialNumberLow"); }

extern "C" bool rasm_sls_symbolic_hotkey_get(const std::uint32_t hot_key) noexcept {
    return rasm::private_spi::contain(false, [&] { return &rasm_raw_cgs_is_symbolic_hot_key_enabled != nullptr ? rasm_raw_cgs_is_symbolic_hot_key_enabled(hot_key) : false; });
}

extern "C" std::int32_t rasm_sls_symbolic_hotkey_set(const std::uint32_t hot_key, const bool enabled) noexcept {
    return rasm::private_spi::contain(static_cast<std::int32_t>(kCGErrorNotImplemented), [&] {
        return &rasm_raw_cgs_set_symbolic_hot_key_enabled != nullptr ? rasm_raw_cgs_set_symbolic_hot_key_enabled(hot_key, enabled) : static_cast<std::int32_t>(kCGErrorNotImplemented);
    });
}
