#pragma once

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// --- [TYPES] ---------------------------------------------------------------------------

enum {
    perf_instructions,
    perf_cycles,
    perf_branch_misses,
    perf_cache_misses,
    perf_event_count,
};

// --- [MODELS] --------------------------------------------------------------------------

typedef struct perf_window {
    int32_t descriptors[perf_event_count];
} perf_window;

typedef struct perf_reading {
    uint64_t count;
    uint64_t enabled;
    uint64_t running;
    uint64_t values[perf_event_count];
} perf_reading;

typedef struct perf_sample {
    perf_reading reading;
    bool available;
} perf_sample;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] perf_window perf_group_open(uint32_t requested);
[[gnu::nothrow]] bool perf_group_enable(perf_window window, bool enabled);
[[gnu::nothrow]] perf_sample perf_group_sample(perf_window window);
[[gnu::nothrow]] void perf_group_close(perf_window window);

#ifdef __cplusplus
}
#endif
