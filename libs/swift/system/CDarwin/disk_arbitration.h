#pragma once

#include <CoreFoundation/CFBase.h>
#include <DiskArbitration/DADissenter.h>
#include <DiskArbitration/DASession.h>

CF_EXTERN_C_BEGIN
CF_ASSUME_NONNULL_BEGIN

#pragma clang attribute push(__attribute__((external_source_symbol(language = "C", defined_in = "DiskArbitration"))), apply_to = any(type_alias, variable, function))

// --- [VALUES] --------------------------------------------------------------------------

extern const CFStringRef kDADiskDescriptionAppearanceTimeKey;

// --- [TYPES] ---------------------------------------------------------------------------

typedef void (*DADiskListCompleteCallback)(void* _Nullable context);

// --- [OPERATIONS] ----------------------------------------------------------------------

extern pid_t DADissenterGetProcessID(DADissenterRef dissenter);

extern void DARegisterDiskListCompleteCallback(DASessionRef session, DADiskListCompleteCallback callback, void* _Nullable context);

#pragma clang attribute pop

CF_ASSUME_NONNULL_END
CF_EXTERN_C_END
