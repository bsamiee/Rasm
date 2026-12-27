#pragma once

#include <IOKit/IOMessage.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum [[clang::enum_extensibility(closed)]] io_system_power_message : uint32_t {
    io_system_power_message_can_sleep = kIOMessageCanSystemSleep,
    io_system_power_message_will_not_sleep = kIOMessageSystemWillNotSleep,
    io_system_power_message_will_sleep = kIOMessageSystemWillSleep,
    io_system_power_message_will_power_on = kIOMessageSystemWillPowerOn,
    io_system_power_message_has_powered_on = kIOMessageSystemHasPoweredOn
} io_system_power_message;

#ifdef __cplusplus
}
#endif
