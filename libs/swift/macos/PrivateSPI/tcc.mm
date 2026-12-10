#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include "tcc.h"

#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFDictionary.h>
#include <CoreFoundation/CFString.h>
#include <mach/message.h>

#include <array>
#include <cstddef>
#include <cstdint>
#include <string>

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
[[gnu::nothrow]] std::int32_t rasm_raw_tcc_access_preflight_with_audit_token(CFStringRef service, audit_token_t token, CFDictionaryRef _Nullable options) __asm__("_TCCAccessPreflightWithAuditToken")
    __attribute__((weak_import));
[[gnu::nothrow]] Boolean rasm_raw_tcc_access_restricted(CFStringRef service) __asm__("_TCCAccessRestricted") __attribute__((weak_import));
[[gnu::nothrow]] Rasm_raw_tcc_service* _Nullable rasm_raw_tcc_service_singleton_for_cf_name(CFStringRef name) __asm__("_tcc_service_singleton_for_CF_name") __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_tcc_authorization_changed_for_service_notification_name(Rasm_raw_tcc_service* service,
                                                                                               char* _Nullable buffer,
                                                                                               std::size_t size) __asm__("_tcc_authorization_changed_for_service_notification_name")
    __attribute__((weak_import));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

constexpr std::array<const CFStringRef*, 15U> k_tcc_services{
    &rasm_raw_tcc_service_accessibility,
    &rasm_raw_tcc_service_apple_events,
    &rasm_raw_tcc_service_camera,
    &rasm_raw_tcc_service_developer_tool,
    &rasm_raw_tcc_service_listen_event,
    &rasm_raw_tcc_service_microphone,
    &rasm_raw_tcc_service_pasteboard,
    &rasm_raw_tcc_service_post_event,
    &rasm_raw_tcc_service_screen_capture,
    &rasm_raw_tcc_service_system_policy_all_files,
    &rasm_raw_tcc_service_system_policy_desktop_folder,
    &rasm_raw_tcc_service_system_policy_documents_folder,
    &rasm_raw_tcc_service_system_policy_downloads_folder,
    &rasm_raw_tcc_service_system_policy_network_volumes,
    &rasm_raw_tcc_service_system_policy_removable_volumes,
};

auto service_key_of(const rasm_tcc_service service) noexcept -> CFStringRef _Nullable {
    const auto index = static_cast<std::size_t>(service);
    const CFStringRef* const slot = index < k_tcc_services.size() ? k_tcc_services[index] : nullptr;
    return slot != nullptr ? *slot : nullptr;
}

auto status_from_raw(const std::int32_t raw) noexcept -> rasm_tcc_status { return raw == 0 ? rasm_tcc_status_granted : (raw == 1 ? rasm_tcc_status_denied : rasm_tcc_status_unknown); }

auto copy_notification_name(Rasm_raw_tcc_service& singleton) -> CFStringRef _Nullable {
    const std::int32_t needed = rasm_raw_tcc_authorization_changed_for_service_notification_name(&singleton, nullptr, 0U);
    if (needed <= 0) {
        return nullptr;
    }
    const auto required = static_cast<std::size_t>(needed);
    std::string buffer(required + 1U, '\0');
    const std::int32_t written = rasm_raw_tcc_authorization_changed_for_service_notification_name(&singleton, buffer.data(), buffer.size());
    if (written != needed) {
        return nullptr;
    }
    return !buffer.empty() && buffer.front() != '\0' ? CFStringCreateWithCString(kCFAllocatorDefault, buffer.c_str(), kCFStringEncodingUTF8) : nullptr;
}

}

extern "C" rasm_tcc_status rasm_tcc_preflight_check(const rasm_tcc_service service) noexcept {
    return rasm::private_spi::contain(rasm_tcc_status_unknown, [&] {
        const CFStringRef _Nullable key = service_key_of(service);
        return (key != nullptr && &rasm_raw_tcc_access_preflight != nullptr) ? status_from_raw(rasm_raw_tcc_access_preflight(key, nullptr)) : rasm_tcc_status_unknown;
    });
}

extern "C" rasm_tcc_status rasm_tcc_audit_token_preflight_check(const rasm_tcc_service service, const audit_token_t token) noexcept {
    return rasm::private_spi::contain(rasm_tcc_status_unknown, [&] {
        const CFStringRef _Nullable key = service_key_of(service);
        return (key != nullptr && &rasm_raw_tcc_access_preflight_with_audit_token != nullptr) ? status_from_raw(rasm_raw_tcc_access_preflight_with_audit_token(key, token, nullptr))
                                                                                              : rasm_tcc_status_unknown;
    });
}

extern "C" bool rasm_tcc_restricted_check(const rasm_tcc_service service) noexcept {
    return rasm::private_spi::contain(false, [&] {
        const CFStringRef _Nullable key = service_key_of(service);
        return key != nullptr && &rasm_raw_tcc_access_restricted != nullptr && rasm_raw_tcc_access_restricted(key) != 0;
    });
}

extern "C" CFStringRef _Nullable rasm_tcc_service_notification_name_copy(const rasm_tcc_service service) noexcept {
    return rasm::private_spi::contain(
        static_cast<CFStringRef _Nullable>(nullptr), [&]->CFStringRef _Nullable {
            const CFStringRef _Nullable key = service_key_of(service);
            if (key == nullptr || &rasm_raw_tcc_service_singleton_for_cf_name == nullptr || &rasm_raw_tcc_authorization_changed_for_service_notification_name == nullptr) {
                return nullptr;
            }
            Rasm_raw_tcc_service* const singleton = rasm_raw_tcc_service_singleton_for_cf_name(key);
            return singleton != nullptr ? copy_notification_name(*singleton) : nullptr;
        });
}
