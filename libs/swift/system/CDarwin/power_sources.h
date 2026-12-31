#pragma once

#include <CoreFoundation/CFBase.h>

CF_EXTERN_C_BEGIN
CF_ASSUME_NONNULL_BEGIN

// --- [VALUES] --------------------------------------------------------------------------

#define kIOPSAccessoryType "Accessory Source"
#define kIOPSAccessoryCategoryKey "Accessory Category"
#define kIOPSAccessoryIdentifierKey "Accessory Identifier"
#define kIOPSGroupIdentifierKey "Group Identifier"
#define kIOPSPartIdentifierKey "Part Identifier"
#define kIOPSPartNameKey "Part Name"
#define kIOPSCombinedPartsKey "Combined Parts"
#define kIOPSAccNotifyAttach "com.apple.system.accpowersources.attach"
#define kIOPSAccNotifyTimeRemaining "com.apple.system.accpowersources.timeremaining"
#define kIOPSAccNotifyPowerSource "com.apple.system.accpowersources.source"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum [[clang::enum_extensibility(closed)]] iops_source_scope : int {
    iops_source_scope_all = 0,
    iops_source_scope_internal CF_SWIFT_NAME(internalBattery) = 1,
    iops_source_scope_ups = 2,
    iops_source_scope_internal_and_ups = 3,
    iops_source_scope_accessories = 4
} iops_source_scope;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[clang::weak_import, gnu::nothrow]] CFTypeRef _Nullable IOPSCopyPowerSourcesByType(iops_source_scope scope) CF_RETURNS_RETAINED;

CF_ASSUME_NONNULL_END
CF_EXTERN_C_END
