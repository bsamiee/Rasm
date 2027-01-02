#pragma once

#include <stdint.h>

#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFString.h>
#include <MacTypes.h>
#include <os/base.h>

CF_EXTERN_C_BEGIN
CF_ASSUME_NONNULL_BEGIN
CF_IMPLICIT_BRIDGING_ENABLED

// --- [VALUES] --------------------------------------------------------------------------

enum : int32_t { ls_default_session_id OS_SWIFT_NAME(kLSDefaultSessionID) = -2 };

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(kLSPermittedFrontASNsArrayKey()) static inline CFStringRef _Nullable ls_permitted_front_asns_array_key(void) {
    extern OS_WEAK_IMPORT const CFStringRef _Nullable ls_permitted_key __asm__("__kLSPermittedFrontASNsArrayKey");
    return &ls_permitted_key != nullptr ? ls_permitted_key : nullptr;
}

// --- [TYPES] ---------------------------------------------------------------------------

#ifdef __swift__
struct ProcessSerialNumber;
#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PROCESSES]

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(ProcessSerialNumber.extractHighAndLowParts(of:self:)) static inline bool ls_asn_extract_high_and_low_parts(
    CFTypeRef serial, ProcessSerialNumber* CF_NOESCAPE process) {
    extern OS_WEAK_IMPORT OS_NOTHROW bool ls_asn_extract(CFTypeRef serial, uint32_t* CF_NOESCAPE high, uint32_t* CF_NOESCAPE low) __asm__("__LSASNExtractHighAndLowParts");
    return &ls_asn_extract != nullptr && ls_asn_extract(serial, &process->highLongOfPSN, &process->lowLongOfPSN);
}

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(LSCopyMetaApplicationInformationItem(_:_:)) static inline CF_RETURNS_RETAINED CFTypeRef
    _Nullable ls_copy_meta_application_information_item(int32_t session, CFStringRef key) {
    extern OS_WEAK_IMPORT OS_NOTHROW CF_RETURNS_RETAINED CFTypeRef _Nullable ls_copy_item(int32_t session, CFStringRef key) __asm__("__LSCopyMetaApplicationInformationItem");
    return &ls_copy_item != nullptr ? ls_copy_item(session, key) : nullptr;
}

CF_IMPLICIT_BRIDGING_DISABLED
CF_ASSUME_NONNULL_END
CF_EXTERN_C_END
