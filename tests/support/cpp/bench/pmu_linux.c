#include "bench/pmu_linux.h"

#include <linux/perf_event.h>
#include <stdint.h>
#include <sys/ioctl.h>
#include <sys/syscall.h>
#include <unistd.h>

// --- [OPERATIONS] ----------------------------------------------------------------------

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

static int32_t leader_of(perf_window window) {
    return window.descriptors[perf_instructions] >= 0    ? window.descriptors[perf_instructions]
           : window.descriptors[perf_cycles] >= 0        ? window.descriptors[perf_cycles]
           : window.descriptors[perf_branch_misses] >= 0 ? window.descriptors[perf_branch_misses]
                                                         : window.descriptors[perf_cache_misses];
}

perf_window perf_group_open(uint32_t requested) {
    const int32_t instructions = (requested & (1U << perf_instructions)) != 0U ? open_event(PERF_COUNT_HW_INSTRUCTIONS, -1) : -1;
    const int32_t cycles = (requested & (1U << perf_cycles)) != 0U ? open_event(PERF_COUNT_HW_CPU_CYCLES, instructions) : -1;
    const int32_t leader = instructions >= 0 ? instructions : cycles;
    const int32_t branches = (requested & (1U << perf_branch_misses)) != 0U ? open_event(PERF_COUNT_HW_BRANCH_MISSES, leader) : -1;
    return (perf_window){.descriptors = {instructions, cycles, branches, (requested & (1U << perf_cache_misses)) != 0U ? open_event(PERF_COUNT_HW_CACHE_MISSES, leader >= 0 ? leader : branches) : -1}};
}

bool perf_group_enable(perf_window window, bool enabled) {
    const int32_t leader = leader_of(window);
    return leader < 0 || ioctl(leader, enabled ? PERF_EVENT_IOC_ENABLE : PERF_EVENT_IOC_DISABLE, (unsigned long)PERF_IOC_FLAG_GROUP) == 0;
}

perf_sample perf_group_sample(perf_window window) {
    const int32_t leader = leader_of(window);
    perf_reading reading = {};
    const ssize_t received = leader >= 0 ? read(leader, &reading, sizeof(reading)) : 0;
    const bool complete = reading.count <= perf_event_count && received == (ssize_t)((3U + reading.count) * sizeof(uint64_t));
    return (perf_sample){.reading = reading, .available = leader >= 0 && complete};
}

static void close_open(int32_t descriptor) { (void)(descriptor >= 0 ? close(descriptor) : 0); }

void perf_group_close(perf_window window) {
    close_open(window.descriptors[perf_cache_misses]);
    close_open(window.descriptors[perf_branch_misses]);
    close_open(window.descriptors[perf_cycles]);
    close_open(window.descriptors[perf_instructions]);
}
