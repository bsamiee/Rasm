#pragma once

#include <CoreFoundation/CFBase.h>

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum [[clang::enum_extensibility(closed)]] __attribute__((swift_name("IOPSSourceScope"))) iops_source_scope : int {
    iops_source_scope_all __attribute__((swift_name("all"))) = 0,
    iops_source_scope_internal __attribute__((swift_name("internalBattery"))) = 1,
    iops_source_scope_ups __attribute__((swift_name("ups"))) = 2,
    iops_source_scope_internal_and_ups __attribute__((swift_name("internalAndUPS"))) = 3,
    iops_source_scope_accessories __attribute__((swift_name("accessories"))) = 4
} iops_source_scope;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[clang::weak_import, gnu::nothrow]] CFTypeRef _Nullable IOPSCopyPowerSourcesByType(iops_source_scope scope) CF_RETURNS_RETAINED;

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
