#pragma once
#pragma clang system_header

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOMessage.h>

CF_EXTERN_C_BEGIN

// --- [CONSTANTS] -----------------------------------------------------------------------

static const IOMessage IOMessageCanSystemSleep CF_SWIFT_NAME(kIOMessageCanSystemSleep) = (IOMessage)kIOMessageCanSystemSleep;
static const IOMessage IOMessageSystemWillNotSleep CF_SWIFT_NAME(kIOMessageSystemWillNotSleep) = (IOMessage)kIOMessageSystemWillNotSleep;
static const IOMessage IOMessageSystemWillSleep CF_SWIFT_NAME(kIOMessageSystemWillSleep) = (IOMessage)kIOMessageSystemWillSleep;
static const IOMessage IOMessageSystemWillPowerOn CF_SWIFT_NAME(kIOMessageSystemWillPowerOn) = (IOMessage)kIOMessageSystemWillPowerOn;
static const IOMessage IOMessageSystemHasPoweredOn CF_SWIFT_NAME(kIOMessageSystemHasPoweredOn) = (IOMessage)kIOMessageSystemHasPoweredOn;

CF_EXTERN_C_END
