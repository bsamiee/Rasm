#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include "tcc.h"

#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFDictionary.h>

#include <climits>
#include <cstddef>
#include <cstdint>

#include "boundary.hpp"

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

struct Rasm_raw_tcc_service;

}

// --- [CONSTANTS] -----------------------------------------------------------------------

extern "C" {

extern const CFStringRef rasm_raw_tcc_service_accessibility __asm__("_kTCCServiceAccessibility") __attribute__((weak_import));
extern const CFStringRef rasm_raw_tcc_service_apple_events __asm__("_kTCCServiceAppleEvents") __attribute__((weak_import));
extern const CFStringRef rasm_raw_tcc_service_camera __asm__("_kTCCServiceCamera") __attribute__((weak_import));
extern const CFStringRef rasm_raw_tcc_service_developer_tool __asm__("_kTCCServiceDeveloperTool") __attribute__((weak_import));
extern const CFStringRef rasm_raw_tcc_service_listen_event __asm__("_kTCCServiceListenEvent") __attribute__((weak_import));
extern const CFStringRef rasm_raw_tcc_service_microphone __asm__("_kTCCServiceMicrophone") __attribute__((weak_import));
extern const CFStringRef rasm_raw_tcc_service_pasteboard __asm__("_kTCCServicePasteboard") __attribute__((weak_import));
extern const CFStringRef rasm_raw_tcc_service_post_event __asm__("_kTCCServicePostEvent") __attribute__((weak_import));
extern const CFStringRef rasm_raw_tcc_service_screen_capture __asm__("_kTCCServiceScreenCapture") __attribute__((weak_import));
extern const CFStringRef rasm_raw_tcc_service_system_policy_all_files __asm__("_kTCCServiceSystemPolicyAllFiles") __attribute__((weak_import));
extern const CFStringRef rasm_raw_tcc_service_system_policy_desktop_folder __asm__("_kTCCServiceSystemPolicyDesktopFolder") __attribute__((weak_import));
extern const CFStringRef rasm_raw_tcc_service_system_policy_documents_folder __asm__("_kTCCServiceSystemPolicyDocumentsFolder") __attribute__((weak_import));
extern const CFStringRef rasm_raw_tcc_service_system_policy_downloads_folder __asm__("_kTCCServiceSystemPolicyDownloadsFolder") __attribute__((weak_import));
extern const CFStringRef rasm_raw_tcc_service_system_policy_network_volumes __asm__("_kTCCServiceSystemPolicyNetworkVolumes") __attribute__((weak_import));
extern const CFStringRef rasm_raw_tcc_service_system_policy_removable_volumes __asm__("_kTCCServiceSystemPolicyRemovableVolumes") __attribute__((weak_import));

[[gnu::nothrow]] std::int32_t rasm_raw_tcc_access_preflight(CFStringRef service, CFDictionaryRef _Nullable options) __asm__("_TCCAccessPreflight") __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_tcc_access_preflight_with_audit_token(CFStringRef service,
                                                                             rasm_audit_token token,
                                                                             CFDictionaryRef _Nullable options) __asm__("_TCCAccessPreflightWithAuditToken") __attribute__((weak_import));
[[gnu::nothrow]] Boolean rasm_raw_tcc_access_restricted(CFStringRef service) __asm__("_TCCAccessRestricted") __attribute__((weak_import));
[[gnu::nothrow]] Rasm_raw_tcc_service* _Nullable rasm_raw_tcc_service_singleton_for_cf_name(CFStringRef name) __asm__("_tcc_service_singleton_for_CF_name") __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_tcc_authorization_changed_for_service_notification_name(Rasm_raw_tcc_service* service,
                                                                                               char* _Nullable buffer,
                                                                                               std::size_t size) __asm__("_tcc_authorization_changed_for_service_notification_name")
    __attribute__((weak_import));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

auto status_from_raw(const std::int32_t raw) noexcept -> rasm_tcc_status { return raw == 0 ? rasm_tcc_status_granted : (raw == 1 ? rasm_tcc_status_denied : rasm_tcc_status_unknown); }

}

extern "C" rasm_tcc_status rasm_tcc_preflight_check(const CFStringRef service) noexcept {
    return rasm::private_spi::contain(rasm_tcc_status_unknown,
                                      [&] { return &rasm_raw_tcc_access_preflight != nullptr ? status_from_raw(rasm_raw_tcc_access_preflight(service, nullptr)) : rasm_tcc_status_unknown; });
}

extern "C" rasm_tcc_status rasm_tcc_audit_token_preflight_check(const CFStringRef service, const rasm_audit_token token) noexcept {
    return rasm::private_spi::contain(rasm_tcc_status_unknown, [&] {
        return &rasm_raw_tcc_access_preflight_with_audit_token != nullptr ? status_from_raw(rasm_raw_tcc_access_preflight_with_audit_token(service, token, nullptr)) : rasm_tcc_status_unknown;
    });
}

extern "C" bool rasm_tcc_restricted_check(const CFStringRef service) noexcept {
    return rasm::private_spi::contain(false, [&] { return &rasm_raw_tcc_access_restricted != nullptr ? rasm_raw_tcc_access_restricted(service) != 0 : false; });
}

extern "C" rasm_tcc_notification_status
rasm_tcc_service_notification_name_read(const CFStringRef service, char* const _Nullable buffer, const std::size_t capacity, std::size_t* const out_length) noexcept {
    return rasm::private_spi::contain(rasm_tcc_notification_status_read_error, [&] {
        *out_length = 0U;
        if (&rasm_raw_tcc_service_singleton_for_cf_name == nullptr || &rasm_raw_tcc_authorization_changed_for_service_notification_name == nullptr) {
            return rasm_tcc_notification_status_service_unavailable;
        }
        Rasm_raw_tcc_service* const singleton = rasm_raw_tcc_service_singleton_for_cf_name(service);
        if (singleton == nullptr) {
            return rasm_tcc_notification_status_service_unavailable;
        }
        const std::int32_t needed = rasm_raw_tcc_authorization_changed_for_service_notification_name(singleton, nullptr, 0U);
        if (needed <= 0) {
            return rasm_tcc_notification_status_read_error;
        }
        const auto required = static_cast<std::size_t>(needed);
        *out_length = required;
        if (buffer == nullptr) {
            return capacity == 0U ? rasm_tcc_notification_status_ok : rasm_tcc_notification_status_read_error;
        }
        if (capacity <= required) {
            return rasm_tcc_notification_status_truncated;
        }
        const std::int32_t written = rasm_raw_tcc_authorization_changed_for_service_notification_name(singleton, buffer, capacity);
        if (written != needed) {
            *out_length = 0U;
            return rasm_tcc_notification_status_read_error;
        }
        return rasm_tcc_notification_status_ok;
    });
}

extern "C" CFStringRef _Nullable rasm_tcc_service_key_accessibility_get() noexcept { return &rasm_raw_tcc_service_accessibility != nullptr ? rasm_raw_tcc_service_accessibility : nullptr; }

extern "C" CFStringRef _Nullable rasm_tcc_service_key_apple_events_get() noexcept { return &rasm_raw_tcc_service_apple_events != nullptr ? rasm_raw_tcc_service_apple_events : nullptr; }

extern "C" CFStringRef _Nullable rasm_tcc_service_key_camera_get() noexcept { return &rasm_raw_tcc_service_camera != nullptr ? rasm_raw_tcc_service_camera : nullptr; }

extern "C" CFStringRef _Nullable rasm_tcc_service_key_developer_tool_get() noexcept { return &rasm_raw_tcc_service_developer_tool != nullptr ? rasm_raw_tcc_service_developer_tool : nullptr; }

extern "C" CFStringRef _Nullable rasm_tcc_service_key_listen_event_get() noexcept { return &rasm_raw_tcc_service_listen_event != nullptr ? rasm_raw_tcc_service_listen_event : nullptr; }

extern "C" CFStringRef _Nullable rasm_tcc_service_key_microphone_get() noexcept { return &rasm_raw_tcc_service_microphone != nullptr ? rasm_raw_tcc_service_microphone : nullptr; }

extern "C" CFStringRef _Nullable rasm_tcc_service_key_pasteboard_get() noexcept { return &rasm_raw_tcc_service_pasteboard != nullptr ? rasm_raw_tcc_service_pasteboard : nullptr; }

extern "C" CFStringRef _Nullable rasm_tcc_service_key_post_event_get() noexcept { return &rasm_raw_tcc_service_post_event != nullptr ? rasm_raw_tcc_service_post_event : nullptr; }

extern "C" CFStringRef _Nullable rasm_tcc_service_key_screen_capture_get() noexcept { return &rasm_raw_tcc_service_screen_capture != nullptr ? rasm_raw_tcc_service_screen_capture : nullptr; }

extern "C" CFStringRef _Nullable rasm_tcc_service_key_system_policy_all_files_get() noexcept {
    return &rasm_raw_tcc_service_system_policy_all_files != nullptr ? rasm_raw_tcc_service_system_policy_all_files : nullptr;
}

extern "C" CFStringRef _Nullable rasm_tcc_service_key_system_policy_desktop_folder_get() noexcept {
    return &rasm_raw_tcc_service_system_policy_desktop_folder != nullptr ? rasm_raw_tcc_service_system_policy_desktop_folder : nullptr;
}

extern "C" CFStringRef _Nullable rasm_tcc_service_key_system_policy_documents_folder_get() noexcept {
    return &rasm_raw_tcc_service_system_policy_documents_folder != nullptr ? rasm_raw_tcc_service_system_policy_documents_folder : nullptr;
}

extern "C" CFStringRef _Nullable rasm_tcc_service_key_system_policy_downloads_folder_get() noexcept {
    return &rasm_raw_tcc_service_system_policy_downloads_folder != nullptr ? rasm_raw_tcc_service_system_policy_downloads_folder : nullptr;
}

extern "C" CFStringRef _Nullable rasm_tcc_service_key_system_policy_network_volumes_get() noexcept {
    return &rasm_raw_tcc_service_system_policy_network_volumes != nullptr ? rasm_raw_tcc_service_system_policy_network_volumes : nullptr;
}

extern "C" CFStringRef _Nullable rasm_tcc_service_key_system_policy_removable_volumes_get() noexcept {
    return &rasm_raw_tcc_service_system_policy_removable_volumes != nullptr ? rasm_raw_tcc_service_system_policy_removable_volumes : nullptr;
}
