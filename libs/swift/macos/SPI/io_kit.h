#pragma once

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOMessage.h>

CF_EXTERN_C_BEGIN

// --- [TYPES] ---------------------------------------------------------------------------

typedef CF_ENUM(IOMessage, rasm_spi_system_power_message) {
    rasm_spi_system_power_message_can_sleep CF_SWIFT_NAME(canSleep) = (IOMessage)kIOMessageCanSystemSleep,
    rasm_spi_system_power_message_will_not_sleep CF_SWIFT_NAME(willNotSleep) = (IOMessage)kIOMessageSystemWillNotSleep,
    rasm_spi_system_power_message_will_sleep CF_SWIFT_NAME(willSleep) = (IOMessage)kIOMessageSystemWillSleep,
    rasm_spi_system_power_message_will_power_on CF_SWIFT_NAME(willPowerOn) = (IOMessage)kIOMessageSystemWillPowerOn,
    rasm_spi_system_power_message_has_powered_on CF_SWIFT_NAME(hasPoweredOn) = (IOMessage)kIOMessageSystemHasPoweredOn,
} CF_SWIFT_NAME(IOSystemPowerMessage);

// --- [CONSTANTS] -----------------------------------------------------------------------

#define kIOUserActivityNotifyName "com.apple.system.powermanagement.useractivity"

enum {
    kIOUserIsActive = 1,
};

CF_EXTERN_C_END
