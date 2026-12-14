#pragma once

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// --- [TYPES] ---------------------------------------------------------------------------

enum rasm_bench_event {
    rasm_bench_lock_contention,
    rasm_bench_retain,
    rasm_bench_release,
    rasm_bench_autorelease,
    rasm_bench_message_send,
    rasm_bench_event_count,
};

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_bench_allocation_counts {
    uint64_t alloc_count;
    uint64_t alloc_bytes;
    uint64_t free_bytes;
    uint64_t peak_live_bytes;
    uint64_t events[rasm_bench_event_count];
} rasm_bench_allocation_counts;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] uint64_t rasm_bench_tracking_epoch();
[[gnu::nothrow]] void rasm_bench_alloc_begin();
[[gnu::nothrow]] void rasm_bench_alloc_resume();
[[gnu::nothrow]] rasm_bench_allocation_counts rasm_bench_alloc_end();
[[gnu::nothrow]] void rasm_bench_record_alloc(size_t bytes, uint64_t epoch, const void* caller);
[[gnu::nothrow]] void rasm_bench_record_free(size_t bytes, uint64_t epoch, const void* caller);
[[gnu::nothrow]] void rasm_bench_record_event(enum rasm_bench_event event, uint64_t epoch);
void rasm_bench_visit_sites(void* context, void (*visit)(void*, const void*, uint64_t, uint64_t));

#ifdef __cplusplus
}
#endif
