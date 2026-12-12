#pragma once

#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFDictionary.h>
#include <mach/message.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef CF_ENUM(int32_t, TCCAccessPreflightResult) {
    kTCCAccessPreflightGranted = 0,
    kTCCAccessPreflightDenied = 1,
    kTCCAccessPreflightUnknown = 2,
};

typedef struct tcc_service* tcc_service_t;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[clang::weak_import, gnu::nothrow]] TCCAccessPreflightResult TCCAccessPreflight(CFStringRef service, CFDictionaryRef _Nullable options);
[[clang::weak_import, gnu::nothrow]] TCCAccessPreflightResult TCCAccessPreflightWithAuditToken(CFStringRef service, audit_token_t token, CFDictionaryRef _Nullable options);
[[clang::weak_import, gnu::nothrow]] Boolean TCCAccessRestricted(CFStringRef service);
[[clang::weak_import, gnu::nothrow]] tcc_service_t _Nullable tcc_service_singleton_for_CF_name(CFStringRef name);
[[clang::weak_import, gnu::nothrow]] int32_t tcc_authorization_changed_for_service_notification_name(tcc_service_t service, char* _Nullable name, size_t size);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
