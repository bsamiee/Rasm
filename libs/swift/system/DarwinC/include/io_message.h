#pragma once

#include <IOKit/IOMessage.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum rasm_io_system_power_message : uint32_t {
    rasm_io_system_power_message_can_sleep = (uint32_t)kIOMessageCanSystemSleep,
    rasm_io_system_power_message_will_not_sleep = (uint32_t)kIOMessageSystemWillNotSleep,
    rasm_io_system_power_message_will_sleep = (uint32_t)kIOMessageSystemWillSleep,
    rasm_io_system_power_message_will_power_on = (uint32_t)kIOMessageSystemWillPowerOn,
    rasm_io_system_power_message_has_powered_on = (uint32_t)kIOMessageSystemHasPoweredOn,
} rasm_io_system_power_message;

#ifdef __cplusplus
}
#endif
