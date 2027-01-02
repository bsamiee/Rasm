#pragma once

#include <CoreFoundation/CFArray.h>
#include <CoreFoundation/CFAvailability.h>
#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFDictionary.h>
#include <CoreFoundation/CFString.h>
#include <IOKit/IOReturn.h>
#include <IOKit/ps/IOPowerSources.h>
#include <os/base.h>

CF_EXTERN_C_BEGIN
CF_ASSUME_NONNULL_BEGIN

// --- [VALUES] --------------------------------------------------------------------------

// --- [KEYS]

#define kIOPSAccessoryType "Accessory Source"
#define kIOPSAccessoryCategoryKey "Accessory Category"
#define kIOPSAccessoryIdentifierKey "Accessory Identifier"
#define kIOPSGroupIdentifierKey "Group Identifier"
#define kIOPSPartIdentifierKey "Part Identifier"
#define kIOPSPartNameKey "Part Name"
#define kIOPSCombinedPartsKey "Combined Parts"

// --- [NOTIFICATIONS]

#define kIOPSAccNotifyAttach "com.apple.system.accpowersources.attach"
#define kIOPSAccNotifyPowerSource "com.apple.system.accpowersources.source"
#define kIOPSAccNotifyTimeRemaining "com.apple.system.accpowersources.timeremaining"

// --- [TYPES] ---------------------------------------------------------------------------

typedef CF_CLOSED_ENUM(int, iops_source_scope) {
    iops_source_scope_all = 0,
    iops_source_scope_internal OS_SWIFT_NAME(internalBattery) = 1,
    iops_source_scope_ups = 2,
    iops_source_scope_internal_and_ups OS_SWIFT_NAME(internalAndUPS) = 3,
    iops_source_scope_accessories = 4
};

// --- [OPERATIONS] ----------------------------------------------------------------------

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(IOPSCopyPowerSources(_:_:)) static inline IOReturn
    iops_copy_power_sources(iops_source_scope scope, CFTypeRef _Nullable CF_RETURNS_RETAINED* _Nonnull CF_NOESCAPE sources) {
    [[clang::weak_import, gnu::nothrow]] extern CFTypeRef _Nullable IOPSCopyPowerSourcesByType(iops_source_scope scope) CF_RETURNS_RETAINED;
    *sources = &IOPSCopyPowerSourcesByType != nullptr ? IOPSCopyPowerSourcesByType(scope) : nullptr;
    return &IOPSCopyPowerSourcesByType == nullptr ? kIOReturnUnsupported : *sources != nullptr ? kIOReturnSuccess : kIOReturnNotFound;
}

CF_IMPLICIT_BRIDGING_ENABLED

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(copyPowerSourcesInfo()) static inline CF_RETURNS_RETAINED CFTypeRef _Nullable iops_copy_info(void) { return IOPSCopyPowerSourcesInfo(); }

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(copyPowerSourcesList(_:)) static inline CF_RETURNS_RETAINED CFArrayRef _Nullable iops_copy_list(CFTypeRef info) { return IOPSCopyPowerSourcesList(info); }

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(copyExternalPowerAdapterDetails()) static inline CF_RETURNS_RETAINED CFDictionaryRef _Nullable iops_copy_adapter_details(void) {
    return IOPSCopyExternalPowerAdapterDetails();
}

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(providingPowerSourceType(_:)) static inline CF_RETURNS_NOT_RETAINED CFStringRef _Nullable iops_providing_type(CFTypeRef info) {
    return IOPSGetProvidingPowerSourceType(info);
}

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(powerSourceDescription(_:_:)) static inline CF_RETURNS_NOT_RETAINED CFDictionaryRef _Nullable iops_source_description(CFTypeRef info, CFTypeRef source) {
    return IOPSGetPowerSourceDescription(info, source);
}

CF_IMPLICIT_BRIDGING_DISABLED
CF_ASSUME_NONNULL_END
CF_EXTERN_C_END
