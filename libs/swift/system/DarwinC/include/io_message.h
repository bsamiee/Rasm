#pragma once

#include <IOKit/IOMessage.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum rasm_io_system_power_message : uint32_t {
    rasm_io_system_power_message_can_sleep = kIOMessageCanSystemSleep,
    rasm_io_system_power_message_will_not_sleep = kIOMessageSystemWillNotSleep,
    rasm_io_system_power_message_will_sleep = kIOMessageSystemWillSleep,
    rasm_io_system_power_message_will_power_on = kIOMessageSystemWillPowerOn,
    rasm_io_system_power_message_has_powered_on = kIOMessageSystemHasPoweredOn,
} rasm_io_system_power_message;

#ifdef __cplusplus
}
#endif
