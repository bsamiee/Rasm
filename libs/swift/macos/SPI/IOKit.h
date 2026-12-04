#pragma once

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOMessage.h>

CF_EXTERN_C_BEGIN

// --- [TYPES] ---------------------------------------------------------------------------

typedef CF_ENUM(IOMessage, IOSystemPowerMessage) {
    IOSystemPowerMessageCanSleep CF_SWIFT_NAME(canSleep) = (IOMessage)kIOMessageCanSystemSleep,
    IOSystemPowerMessageWillNotSleep CF_SWIFT_NAME(willNotSleep) = (IOMessage)kIOMessageSystemWillNotSleep,
    IOSystemPowerMessageWillSleep CF_SWIFT_NAME(willSleep) = (IOMessage)kIOMessageSystemWillSleep,
    IOSystemPowerMessageWillPowerOn CF_SWIFT_NAME(willPowerOn) = (IOMessage)kIOMessageSystemWillPowerOn,
    IOSystemPowerMessageHasPoweredOn CF_SWIFT_NAME(hasPoweredOn) = (IOMessage)kIOMessageSystemHasPoweredOn,
};

CF_EXTERN_C_END
