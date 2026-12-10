#pragma once

#include <CoreFoundation/CFBase.h>
#include <mach/message.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

enum rasm_tcc_status : uint32_t {
    rasm_tcc_status_granted = 0U,
    rasm_tcc_status_denied = 1U,
    rasm_tcc_status_unknown = 2U,
};

enum rasm_tcc_service : uint32_t {
    rasm_tcc_service_accessibility = 0U,
    rasm_tcc_service_apple_events = 1U,
    rasm_tcc_service_camera = 2U,
    rasm_tcc_service_developer_tool = 3U,
    rasm_tcc_service_listen_event = 4U,
    rasm_tcc_service_microphone = 5U,
    rasm_tcc_service_pasteboard = 6U,
    rasm_tcc_service_post_event = 7U,
    rasm_tcc_service_screen_capture = 8U,
    rasm_tcc_service_all_files = 9U,
    rasm_tcc_service_desktop_folder = 10U,
    rasm_tcc_service_documents_folder = 11U,
    rasm_tcc_service_downloads_folder = 12U,
    rasm_tcc_service_network_volumes = 13U,
    rasm_tcc_service_removable_volumes = 14U,
};

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] enum rasm_tcc_status rasm_tcc_preflight_check(enum rasm_tcc_service service);
[[gnu::nothrow]] enum rasm_tcc_status rasm_tcc_audit_token_preflight_check(enum rasm_tcc_service service, audit_token_t token);
[[gnu::nothrow]] bool rasm_tcc_restricted_check(enum rasm_tcc_service service);
[[gnu::nothrow]] CFStringRef _Nullable rasm_tcc_service_notification_name_copy(enum rasm_tcc_service service) CF_RETURNS_RETAINED;

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
