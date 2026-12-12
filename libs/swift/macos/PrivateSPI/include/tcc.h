#pragma once

#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFDictionary.h>
#include <mach/message.h>
#include <stddef.h>
#include <stdint.h>

#include "weak_symbol.h"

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

#define TCC_SERVICE_IDENTIFIERS(X, sep) \
    X(Accessibility) sep X(ScreenCapture) \
    sep X(PostEvent) \
    sep X(ListenEvent) \
    sep X(AppleEvents) \
    sep X(Camera) \
    sep X(Microphone) \
    sep X(Pasteboard) \
    sep X(DeveloperTool) \
    sep X(SystemPolicyAllFiles) \
    sep X(SystemPolicyDesktopFolder) \
    sep X(SystemPolicyDocumentsFolder) \
    sep X(SystemPolicyDownloadsFolder) \
    sep X(SystemPolicyNetworkVolumes) \
    sep X(SystemPolicyRemovableVolumes)

#define TCC_SERVICE_CASE(name) kTCCServiceIdentifier##name
#define TCC_SERVICE_COMMA ,
typedef CF_ENUM(int32_t, TCCServiceIdentifier) {
    TCC_SERVICE_IDENTIFIERS(TCC_SERVICE_CASE, TCC_SERVICE_COMMA),
};
#undef TCC_SERVICE_CASE
#undef TCC_SERVICE_COMMA
#define TCC_SERVICE_NO_SEPARATOR

// --- [CONSTANTS] -----------------------------------------------------------------------

#define TCC_SERVICE_CONSTANT(name) [[clang::weak_import]] extern const CFStringRef kTCCService##name;
TCC_SERVICE_IDENTIFIERS(TCC_SERVICE_CONSTANT, TCC_SERVICE_NO_SEPARATOR)
#undef TCC_SERVICE_CONSTANT

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] static inline CFStringRef _Nullable tcc_service_identifier_get_name(TCCServiceIdentifier service) CF_RETURNS_NOT_RETAINED CF_SWIFT_NAME(getter:TCCServiceIdentifier.name(self:)) {
#define TCC_SERVICE_NAME(name) \
    case kTCCServiceIdentifier##name: \
        return &kTCCService##name == NULL ? NULL : kTCCService##name;
    switch (service) { TCC_SERVICE_IDENTIFIERS(TCC_SERVICE_NAME, TCC_SERVICE_NO_SEPARATOR) }
#undef TCC_SERVICE_NAME
    return NULL;
}

#undef TCC_SERVICE_IDENTIFIERS
#undef TCC_SERVICE_NO_SEPARATOR

[[clang::weak_import, gnu::nothrow]] TCCAccessPreflightResult TCCAccessPreflight(CFStringRef service, CFDictionaryRef _Nullable options);
[[clang::weak_import, gnu::nothrow]] TCCAccessPreflightResult TCCAccessPreflightWithAuditToken(CFStringRef service, audit_token_t token, CFDictionaryRef _Nullable options);
[[clang::weak_import, gnu::nothrow]] Boolean TCCAccessRestricted(CFStringRef service);
SPI_WEAK_FUNCTION(tcc_service_t _Nullable, tcc_service_singleton_for_CF_name, CFStringRef name);
SPI_WEAK_FUNCTION(int32_t, tcc_authorization_changed_for_service_notification_name, tcc_service_t service, char* _Nullable name, size_t size);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
