#pragma once

#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFDictionary.h>
#include <MacTypes.h>
#include <mach/message.h>
#include <ptrcheck.h>
#include <stddef.h>
#include <stdint.h>

#include "weak_symbol.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum [[clang::enum_extensibility(open)]] tcc_access_preflight_result : int32_t {
    tcc_access_preflight_granted = 0,
    tcc_access_preflight_denied = 1,
    tcc_access_preflight_unknown = 2,
} tcc_access_preflight_result;

typedef struct tcc_service* tcc_service_ref;

#define TCC_SERVICE_IDENTIFIERS(X, separator) \
    X(accessibility, Accessibility) \
    separator X(screen_capture, ScreenCapture) \
    separator X(post_event, PostEvent) \
    separator X(listen_event, ListenEvent) \
    separator X(apple_events, AppleEvents) \
    separator X(camera, Camera) \
    separator X(microphone, Microphone) \
    separator X(pasteboard, Pasteboard) \
    separator X(developer_tool, DeveloperTool) \
    separator X(system_policy_all_files, SystemPolicyAllFiles) \
    separator X(system_policy_desktop_folder, SystemPolicyDesktopFolder) \
    separator X(system_policy_documents_folder, SystemPolicyDocumentsFolder) \
    separator X(system_policy_downloads_folder, SystemPolicyDownloadsFolder) \
    separator X(system_policy_network_volumes, SystemPolicyNetworkVolumes) \
    separator X(system_policy_removable_volumes, SystemPolicyRemovableVolumes)

#define TCC_SERVICE_CASE(identifier, symbol) tcc_service_identifier_##identifier
#define TCC_SERVICE_COMMA ,

typedef enum [[clang::enum_extensibility(open)]] tcc_service_identifier : int32_t {
    TCC_SERVICE_IDENTIFIERS(TCC_SERVICE_CASE, TCC_SERVICE_COMMA),
} tcc_service_identifier;

#undef TCC_SERVICE_COMMA
#undef TCC_SERVICE_CASE

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] static inline CFStringRef _Nullable tcc_service_identifier_get_name(tcc_service_identifier service) CF_RETURNS_NOT_RETAINED {
#define TCC_SERVICE_SYMBOL(identifier, symbol) [[clang::weak_import]] extern const CFStringRef kTCCService##symbol;
#define TCC_SERVICE_NAME(identifier, symbol) &kTCCService##symbol,
    TCC_SERVICE_IDENTIFIERS(TCC_SERVICE_SYMBOL, )
    static const CFStringRef _Nullable* const names[] = {TCC_SERVICE_IDENTIFIERS(TCC_SERVICE_NAME, )};
    const CFStringRef _Nullable* const name = (uint32_t)service < sizeof(names) / sizeof(*names) ? names[service] : nullptr;
    return name != nullptr ? *name : nullptr;
#undef TCC_SERVICE_NAME
#undef TCC_SERVICE_SYMBOL
}

#undef TCC_SERVICE_IDENTIFIERS

[[clang::weak_import, gnu::nothrow]] tcc_access_preflight_result TCCAccessPreflight(CFStringRef service, CFDictionaryRef _Nullable options);
[[clang::weak_import, gnu::nothrow]] tcc_access_preflight_result TCCAccessPreflightWithAuditToken(CFStringRef service, audit_token_t token, CFDictionaryRef _Nullable options);
[[clang::weak_import, gnu::nothrow]] Boolean TCCAccessRestricted(CFStringRef service);
SPI_WEAK_FUNCTION(tcc_service_ref _Nullable, tcc_service_singleton_for_CF_name, CFStringRef name);
SPI_WEAK_FUNCTION(int32_t, tcc_authorization_changed_for_service_notification_name, tcc_service_ref service, char* __counted_by_or_null(size) _Nullable CF_NOESCAPE name, size_t size);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
