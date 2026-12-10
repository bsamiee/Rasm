#pragma once

#include <CoreFoundation/CFBase.h>
#include <stddef.h>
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

enum rasm_tcc_notification_status : uint32_t {
    rasm_tcc_notification_status_ok = 0U,
    rasm_tcc_notification_status_service_unavailable = 1U,
    rasm_tcc_notification_status_truncated = 2U,
    rasm_tcc_notification_status_read_error = 3U,
};

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_audit_token {
    uint32_t val[8];
} rasm_audit_token;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [AUTHORIZATION]

[[gnu::nothrow]] enum rasm_tcc_status rasm_tcc_preflight_check(CFStringRef service);
[[gnu::nothrow]] enum rasm_tcc_status rasm_tcc_audit_token_preflight_check(CFStringRef service, rasm_audit_token token);
[[gnu::nothrow]] bool rasm_tcc_restricted_check(CFStringRef service);
[[gnu::nothrow]] enum rasm_tcc_notification_status rasm_tcc_service_notification_name_read(CFStringRef service, char* _Nullable buffer, size_t capacity, size_t* out_length);

// --- [SERVICES]

[[gnu::nothrow]] CFStringRef _Nullable rasm_tcc_service_key_accessibility_get() CF_RETURNS_NOT_RETAINED;
[[gnu::nothrow]] CFStringRef _Nullable rasm_tcc_service_key_apple_events_get() CF_RETURNS_NOT_RETAINED;
[[gnu::nothrow]] CFStringRef _Nullable rasm_tcc_service_key_camera_get() CF_RETURNS_NOT_RETAINED;
[[gnu::nothrow]] CFStringRef _Nullable rasm_tcc_service_key_developer_tool_get() CF_RETURNS_NOT_RETAINED;
[[gnu::nothrow]] CFStringRef _Nullable rasm_tcc_service_key_listen_event_get() CF_RETURNS_NOT_RETAINED;
[[gnu::nothrow]] CFStringRef _Nullable rasm_tcc_service_key_microphone_get() CF_RETURNS_NOT_RETAINED;
[[gnu::nothrow]] CFStringRef _Nullable rasm_tcc_service_key_pasteboard_get() CF_RETURNS_NOT_RETAINED;
[[gnu::nothrow]] CFStringRef _Nullable rasm_tcc_service_key_post_event_get() CF_RETURNS_NOT_RETAINED;
[[gnu::nothrow]] CFStringRef _Nullable rasm_tcc_service_key_screen_capture_get() CF_RETURNS_NOT_RETAINED;
[[gnu::nothrow]] CFStringRef _Nullable rasm_tcc_service_key_system_policy_all_files_get() CF_RETURNS_NOT_RETAINED;
[[gnu::nothrow]] CFStringRef _Nullable rasm_tcc_service_key_system_policy_desktop_folder_get() CF_RETURNS_NOT_RETAINED;
[[gnu::nothrow]] CFStringRef _Nullable rasm_tcc_service_key_system_policy_documents_folder_get() CF_RETURNS_NOT_RETAINED;
[[gnu::nothrow]] CFStringRef _Nullable rasm_tcc_service_key_system_policy_downloads_folder_get() CF_RETURNS_NOT_RETAINED;
[[gnu::nothrow]] CFStringRef _Nullable rasm_tcc_service_key_system_policy_network_volumes_get() CF_RETURNS_NOT_RETAINED;
[[gnu::nothrow]] CFStringRef _Nullable rasm_tcc_service_key_system_policy_removable_volumes_get() CF_RETURNS_NOT_RETAINED;

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
