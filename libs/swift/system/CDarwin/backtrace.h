#pragma once

#include <mach/arm/thread_status.h>
#include <mach/kern_return.h>
#include <mach/mach_types.h>
#include <mach/message.h>
#include <mach/port.h>
#include <mach/thread_act.h>
#include <mach/thread_status.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] static inline size_t thread_suspended_backtrace(thread_act_t thread, uintptr_t stack_end, uintptr_t* _Nullable addresses, size_t limit) {
    static const uintptr_t address_bits = 0x00007FFFFFFFFFFF;
    mach_port_t token = MACH_PORT_NULL;
    if (limit == 0 || thread_suspend2(thread, &token) != KERN_SUCCESS) {
        return 0;
    }
    arm_thread_state64_t state;
    mach_msg_type_number_t words = ARM_THREAD_STATE64_COUNT;
    size_t count = 0;
    if (thread_get_state(thread, ARM_THREAD_STATE64, (thread_state_t)&state, &words) == KERN_SUCCESS) {
        const uintptr_t caller = (uintptr_t)arm_thread_state64_get_lr(state) & address_bits;
        uintptr_t lowest = (uintptr_t)arm_thread_state64_get_sp(state) & address_bits;
        uintptr_t frame = (uintptr_t)arm_thread_state64_get_fp(state) & address_bits;
        addresses[count++] = (uintptr_t)arm_thread_state64_get_pc(state) & address_bits;
        if (count < limit && caller != 0) {
            addresses[count++] = caller;
        }
        while (count < limit && frame >= lowest && frame % sizeof(uintptr_t) == 0 && frame + 2 * sizeof(uintptr_t) <= stack_end) {
            const uintptr_t* const record = (const uintptr_t*)frame;
            const uintptr_t address = record[1] & address_bits;
            if (address == 0) {
                break;
            }
            if (count != 2 || address != caller) {
                addresses[count++] = address;
            }
            lowest = frame + 2 * sizeof(uintptr_t);
            frame = record[0] & address_bits;
        }
    }
    thread_resume2(token);
    return count;
}

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
