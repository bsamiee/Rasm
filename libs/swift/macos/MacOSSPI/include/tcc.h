#pragma once

#include <stddef.h>
#include <stdint.h>

#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFDictionary.h>
#include <MacTypes.h>
#include <mach/message.h>
#include <ptrcheck.h>

#include "weak_symbol.h"

CF_EXTERN_C_BEGIN
CF_ASSUME_NONNULL_BEGIN

// --- [VALUES] --------------------------------------------------------------------------

#define TCC_SERVICE_IDENTIFIERS(X) \
    X(accessibility, Accessibility) \
    X(screen_capture, ScreenCapture) \
    X(post_event, PostEvent) \
    X(listen_event, ListenEvent) \
    X(apple_events, AppleEvents) \
    X(camera, Camera) \
    X(microphone, Microphone) \
    X(pasteboard, Pasteboard) \
    X(developer_tool, DeveloperTool) \
    X(system_policy_all_files, SystemPolicyAllFiles) \
    X(system_policy_desktop_folder, SystemPolicyDesktopFolder) \
    X(system_policy_documents_folder, SystemPolicyDocumentsFolder) \
    X(system_policy_downloads_folder, SystemPolicyDownloadsFolder) \
    X(system_policy_network_volumes, SystemPolicyNetworkVolumes) \
    X(system_policy_removable_volumes, SystemPolicyRemovableVolumes) \
    X(bluetooth_always, BluetoothAlways)

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct tcc_service* tcc_service_ref;

typedef enum [[clang::enum_extensibility(open)]] tcc_access_preflight_result : int32_t {
    tcc_access_preflight_granted = 0,
    tcc_access_preflight_denied = 1,
    tcc_access_preflight_unknown = 2
} tcc_access_preflight_result;

#define TCC_SERVICE_ENUMERATOR(identifier, symbol) tcc_service_identifier_##identifier,

typedef enum [[clang::enum_extensibility(open)]] tcc_service_identifier : int32_t { TCC_SERVICE_IDENTIFIERS(TCC_SERVICE_ENUMERATOR) } tcc_service_identifier;

#undef TCC_SERVICE_ENUMERATOR

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SERVICES]

[[gnu::nothrow]] CF_SWIFT_NAME(getter:tcc_service_identifier.name(self:)) static inline CFStringRef _Nullable tcc_service_identifier_get_name(tcc_service_identifier service) CF_RETURNS_NOT_RETAINED {
#define TCC_SERVICE_SYMBOL(identifier, symbol) [[clang::weak_import]] extern const CFStringRef _Nullable kTCCService##symbol;
    TCC_SERVICE_IDENTIFIERS(TCC_SERVICE_SYMBOL)
#undef TCC_SERVICE_SYMBOL

#define TCC_SERVICE_NAME(identifier, symbol) &kTCCService##symbol,
    static const CFStringRef _Nullable* const _Nullable names[] = {TCC_SERVICE_IDENTIFIERS(TCC_SERVICE_NAME)};
#undef TCC_SERVICE_NAME

    constexpr int32_t count = sizeof(names) / sizeof(*names);
    const CFStringRef _Nullable* const _Nullable address = service >= 0 && service < count ? names[service] : nullptr;
    return address != nullptr ? *address : nullptr;
}

#undef TCC_SERVICE_IDENTIFIERS

SPI_WEAK_SYMBOL(tcc_service_ref _Nullable, tcc_service_singleton_for_cf_name, tcc_service_singleton_for_CF_name, CFStringRef name);

SPI_WEAK_SYMBOL(int32_t,
    tcc_authorization_changed_for_service_notification_name,
    tcc_authorization_changed_for_service_notification_name,
    tcc_service_ref service,
    char* __counted_by_or_null(size) _Nullable CF_NOESCAPE name,
    size_t size);

// --- [ACCESS]

SPI_WEAK_SYMBOL(tcc_access_preflight_result, tcc_access_preflight, TCCAccessPreflight, CFStringRef service, CFDictionaryRef _Nullable options);
SPI_WEAK_SYMBOL(tcc_access_preflight_result, tcc_access_preflight_with_audit_token, TCCAccessPreflightWithAuditToken, CFStringRef service, audit_token_t token, CFDictionaryRef _Nullable options);
SPI_WEAK_SYMBOL(Boolean, tcc_access_restricted, TCCAccessRestricted, CFStringRef service);

CF_ASSUME_NONNULL_END
CF_EXTERN_C_END
