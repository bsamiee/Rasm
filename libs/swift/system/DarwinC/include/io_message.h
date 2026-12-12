#pragma once

#include <IOKit/IOMessage.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum [[clang::enum_extensibility(closed)]] __attribute__((swift_name("IOSystemPowerMessage"))) io_system_power_message : uint32_t {
    io_system_power_message_can_sleep __attribute__((swift_name("canSleep"))) = kIOMessageCanSystemSleep,
    io_system_power_message_will_not_sleep __attribute__((swift_name("willNotSleep"))) = kIOMessageSystemWillNotSleep,
    io_system_power_message_will_sleep __attribute__((swift_name("willSleep"))) = kIOMessageSystemWillSleep,
    io_system_power_message_will_power_on __attribute__((swift_name("willPowerOn"))) = kIOMessageSystemWillPowerOn,
    io_system_power_message_has_powered_on __attribute__((swift_name("hasPoweredOn"))) = kIOMessageSystemHasPoweredOn,
} io_system_power_message;

#ifdef __cplusplus
}
#endif
