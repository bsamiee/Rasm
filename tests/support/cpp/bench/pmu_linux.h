#pragma once

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// --- [TYPES] ---------------------------------------------------------------------------

enum Perf_event {
    perf_instructions,
    perf_cycles,
    perf_event_count,
};

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Pmu_window {
    int32_t descriptors[perf_event_count];
} Pmu_window;

typedef struct Perf_reading {
    uint64_t count;
    uint64_t enabled;
    uint64_t running;
    uint64_t values[perf_event_count];
} Perf_reading;

typedef struct Perf_sample {
    Perf_reading reading;
    bool available;
} Perf_sample;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] Pmu_window perf_group_open();
[[gnu::nothrow]] void perf_group_enable(Pmu_window window, bool enabled);
[[gnu::nothrow]] Perf_sample perf_group_sample(Pmu_window window);
[[gnu::nothrow]] void perf_group_close(Pmu_window window);

#ifdef __cplusplus
}
#endif
