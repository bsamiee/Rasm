#pragma once

#include <stdint.h>

#include <IOKit/IOMessage.h>
#include <os/base.h>

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum [[clang::enum_extensibility(closed)]] OS_SWIFT_NAME(SystemPowerMessage) io_system_power_message : uint32_t {
    io_system_power_message_can_sleep OS_SWIFT_NAME(canSleep) = kIOMessageCanSystemSleep,
    io_system_power_message_will_not_sleep OS_SWIFT_NAME(willNotSleep) = kIOMessageSystemWillNotSleep,
    io_system_power_message_will_sleep OS_SWIFT_NAME(willSleep) = kIOMessageSystemWillSleep,
    io_system_power_message_will_power_on OS_SWIFT_NAME(willPowerOn) = kIOMessageSystemWillPowerOn,
    io_system_power_message_has_powered_on OS_SWIFT_NAME(hasPoweredOn) = kIOMessageSystemHasPoweredOn
} io_system_power_message;
