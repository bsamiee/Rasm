#include "bench/pmu_linux.h"

#include <linux/perf_event.h>
#include <stdint.h>
#include <sys/ioctl.h>
#include <sys/syscall.h>
#include <unistd.h>

// --- [OPERATIONS] ----------------------------------------------------------------------

static int32_t leader_of(perf_window window) { return window.descriptors[perf_instructions] >= 0 ? window.descriptors[perf_instructions] : window.descriptors[perf_cycles]; }

static int32_t open_event(enum perf_hw_id event, int32_t leader) {
    struct perf_event_attr attributes = {
        .type = PERF_TYPE_HARDWARE,
        .size = sizeof(attributes),
        .config = event,
        .read_format = (uint64_t)PERF_FORMAT_GROUP | (uint64_t)PERF_FORMAT_TOTAL_TIME_ENABLED | (uint64_t)PERF_FORMAT_TOTAL_TIME_RUNNING,
        .disabled = leader < 0,
        .exclude_kernel = 1,
        .exclude_hv = 1,
    };
    return (int32_t)syscall(SYS_perf_event_open, &attributes, 0, -1, leader, PERF_FLAG_FD_CLOEXEC);
}

perf_window perf_group_open() {
    const int32_t instructions = open_event(PERF_COUNT_HW_INSTRUCTIONS, -1);
    return (perf_window){.descriptors = {[perf_instructions] = instructions, [perf_cycles] = open_event(PERF_COUNT_HW_CPU_CYCLES, instructions)}};
}

void perf_group_enable(perf_window window, bool enabled) {
    const int32_t leader = leader_of(window);
    if (leader >= 0) {
        (void)ioctl(leader, enabled ? PERF_EVENT_IOC_ENABLE : PERF_EVENT_IOC_DISABLE, (unsigned long)PERF_IOC_FLAG_GROUP);
    }
}

perf_sample perf_group_sample(perf_window window) {
    const int32_t leader = leader_of(window);
    perf_reading reading = {};
    const ssize_t received = leader >= 0 ? read(leader, &reading, sizeof(reading)) : 0;
    return (perf_sample){.reading = reading, .available = received > 0};
}

static void close_if_open(int32_t descriptor) {
    if (descriptor >= 0) {
        (void)close(descriptor);
    }
}

void perf_group_close(perf_window window) {
    close_if_open(window.descriptors[perf_cycles]);
    close_if_open(window.descriptors[perf_instructions]);
}
