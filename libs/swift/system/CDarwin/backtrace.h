#pragma once

#include <mach/arm/thread_status.h>
#include <mach/arm/vm_param.h>
#include <mach/kern_return.h>
#include <mach/mach_types.h>
#include <mach/message.h>
#include <mach/port.h>
#include <mach/thread_act.h>
#include <mach/thread_status.h>
#include <os/base.h>
#include <pthread/stack_np.h>
#include <ptrcheck.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] static inline size_t thread_suspended_backtrace(thread_act_t thread, uintptr_t stack_end, uintptr_t* __counted_by_or_null(limit) _Nullable OS_NOESCAPE addresses, size_t limit) {
    mach_port_t token = MACH_PORT_NULL;
    if (addresses == nullptr || limit == 0 || thread_suspend2(thread, &token) != KERN_SUCCESS) {
        return 0;
    }
    arm_thread_state64_t state;
    mach_msg_type_number_t words = ARM_THREAD_STATE64_COUNT;
    size_t count = 0;
    if (thread_get_state(thread, ARM_THREAD_STATE64, (thread_state_t)&state, &words) == KERN_SUCCESS) {
        const size_t frame_size = 2 * sizeof(uintptr_t);
        uintptr_t caller = arm_thread_state64_get_lr(state) & MACH_VM_ADDRESS_MASK;
        uintptr_t lowest = arm_thread_state64_get_sp(state) & MACH_VM_ADDRESS_MASK;
        uintptr_t frame = arm_thread_state64_get_fp(state) & MACH_VM_ADDRESS_MASK;
        addresses[count++] = arm_thread_state64_get_pc(state) & MACH_VM_ADDRESS_MASK;
        if (count < limit && caller != 0) {
            addresses[count++] = caller;
        }
        while (count < limit && frame != 0 && frame >= lowest && frame <= stack_end && stack_end - frame >= frame_size && __builtin_is_aligned(frame, alignof(uintptr_t))) {
            uintptr_t address = 0;
            lowest = frame + frame_size;
            frame = pthread_stack_frame_decode_np(frame, &address) & MACH_VM_ADDRESS_MASK;
            address &= MACH_VM_ADDRESS_MASK;
            if (address == 0) {
                break;
            }
            if (address != caller) {
                addresses[count++] = address;
            }
            caller = 0;
        }
    }
    thread_resume2(token);
    return count;
}

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
