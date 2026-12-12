#pragma once

#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFDictionary.h>
#include <MacTypes.h>
#include <mach/message.h>
#include <stddef.h>
#include <stdint.h>

#include "weak_symbol.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum [[clang::enum_extensibility(open)]] CF_SWIFT_NAME(TCCAccessPreflightResult) tcc_access_preflight_result : int32_t {
    tcc_access_preflight_granted CF_SWIFT_NAME(granted) = 0,
        tcc_access_preflight_denied CF_SWIFT_NAME(denied) = 1,
            tcc_access_preflight_unknown CF_SWIFT_NAME(unknown) = 2,
        } tcc_access_preflight_result;

typedef struct tcc_service* tcc_service_t;

#define TCC_SERVICE_IDENTIFIERS(X, separator) \
    X(accessibility, Accessibility, accessibility) \
    separator X(screen_capture, ScreenCapture, screenCapture) \
    separator X(post_event, PostEvent, postEvent) \
    separator X(listen_event, ListenEvent, listenEvent) \
    separator X(apple_events, AppleEvents, appleEvents) \
    separator X(camera, Camera, camera) \
    separator X(microphone, Microphone, microphone) \
    separator X(pasteboard, Pasteboard, pasteboard) \
    separator X(developer_tool, DeveloperTool, developerTool) \
    separator X(system_policy_all_files, SystemPolicyAllFiles, systemPolicyAllFiles) \
    separator X(system_policy_desktop_folder, SystemPolicyDesktopFolder, systemPolicyDesktopFolder) \
    separator X(system_policy_documents_folder, SystemPolicyDocumentsFolder, systemPolicyDocumentsFolder) \
    separator X(system_policy_downloads_folder, SystemPolicyDownloadsFolder, systemPolicyDownloadsFolder) \
    separator X(system_policy_network_volumes, SystemPolicyNetworkVolumes, systemPolicyNetworkVolumes) \
    separator X(system_policy_removable_volumes, SystemPolicyRemovableVolumes, systemPolicyRemovableVolumes)

#define TCC_SERVICE_CASE(identifier, symbol, swift) tcc_service_identifier_##identifier CF_SWIFT_NAME(swift)
#define TCC_SERVICE_COMMA ,

typedef enum [[clang::enum_extensibility(open)]] CF_SWIFT_NAME(TCCServiceIdentifier) tcc_service_identifier : int32_t {
    TCC_SERVICE_IDENTIFIERS(TCC_SERVICE_CASE, TCC_SERVICE_COMMA),
} tcc_service_identifier;

#undef TCC_SERVICE_COMMA
#undef TCC_SERVICE_CASE

// --- [CONSTANTS] -----------------------------------------------------------------------

#define TCC_SERVICE_CONSTANT(identifier, symbol, swift) [[clang::weak_import]] extern const CFStringRef kTCCService##symbol;
TCC_SERVICE_IDENTIFIERS(TCC_SERVICE_CONSTANT, )
#undef TCC_SERVICE_CONSTANT

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] static inline CFStringRef _Nullable tcc_service_identifier_get_name(tcc_service_identifier service) CF_RETURNS_NOT_RETAINED CF_SWIFT_NAME(getter:TCCServiceIdentifier.name(self:)) {
#define TCC_SERVICE_NAME(identifier, symbol, swift) \
    case tcc_service_identifier_##identifier: \
        return &kTCCService##symbol != NULL ? kTCCService##symbol : NULL;
    switch (service) {
        TCC_SERVICE_IDENTIFIERS(TCC_SERVICE_NAME, )
    default:
        return NULL;
    }
#undef TCC_SERVICE_NAME
}

#undef TCC_SERVICE_IDENTIFIERS

[[clang::weak_import, gnu::nothrow]] tcc_access_preflight_result TCCAccessPreflight(CFStringRef service, CFDictionaryRef _Nullable options);
[[clang::weak_import, gnu::nothrow]] tcc_access_preflight_result TCCAccessPreflightWithAuditToken(CFStringRef service, audit_token_t token, CFDictionaryRef _Nullable options);
[[clang::weak_import, gnu::nothrow]] Boolean TCCAccessRestricted(CFStringRef service);
SPI_WEAK_FUNCTION(tcc_service_t _Nullable, tcc_service_singleton_for_CF_name, CFStringRef name);
SPI_WEAK_FUNCTION(int32_t, tcc_authorization_changed_for_service_notification_name, tcc_service_t service, char* _Nullable name, size_t size);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
