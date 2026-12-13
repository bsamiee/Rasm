#define _DEFAULT_SOURCE 1

#include "bench/pmu_linux.h"

#include <linux/perf_event.h>
#include <stdint.h>
#include <sys/ioctl.h>
#include <sys/syscall.h>
#include <unistd.h>

// --- [OPERATIONS] ----------------------------------------------------------------------

static int32_t leader_of(Pmu_window window) { return window.descriptors[perf_instructions] >= 0 ? window.descriptors[perf_instructions] : window.descriptors[perf_cycles]; }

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

Pmu_window perf_group_open() {
    const int32_t instructions = open_event(PERF_COUNT_HW_INSTRUCTIONS, -1);
    return (Pmu_window){.descriptors = {[perf_instructions] = instructions, [perf_cycles] = open_event(PERF_COUNT_HW_CPU_CYCLES, instructions)}};
}

void perf_group_enable(Pmu_window window, bool enabled) {
    const int32_t leader = leader_of(window);
    if (leader >= 0) {
        (void)ioctl(leader, enabled ? PERF_EVENT_IOC_ENABLE : PERF_EVENT_IOC_DISABLE, (unsigned long)PERF_IOC_FLAG_GROUP);
    }
}

Perf_sample perf_group_sample(Pmu_window window) {
    const int32_t leader = leader_of(window);
    Perf_sample sample = {};
    sample.available = leader >= 0 && read(leader, &sample.reading, sizeof(sample.reading)) > 0;
    return sample;
}

void perf_group_close(Pmu_window window) {
    for (int32_t event = 0; event < perf_event_count; ++event) {
        if (window.descriptors[event] >= 0) {
            (void)close(window.descriptors[event]);
        }
    }
}
