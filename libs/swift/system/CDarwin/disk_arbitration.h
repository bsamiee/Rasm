#pragma once

#include <CoreFoundation/CFBase.h>
#include <DiskArbitration/DADissenter.h>
#include <DiskArbitration/DASession.h>

CF_EXTERN_C_BEGIN
CF_ASSUME_NONNULL_BEGIN

// --- [TYPES] ---------------------------------------------------------------------------

typedef void (*DADiskListCompleteCallback)(void* _Nullable context);

// --- [CONSTANTS] -----------------------------------------------------------------------

extern const CFStringRef kDADiskDescriptionAppearanceTimeKey;

// --- [OPERATIONS] ----------------------------------------------------------------------

pid_t DADissenterGetProcessID(DADissenterRef dissenter);
void DARegisterDiskListCompleteCallback(DASessionRef session, DADiskListCompleteCallback callback, void* _Nullable context);

CF_ASSUME_NONNULL_END
CF_EXTERN_C_END
