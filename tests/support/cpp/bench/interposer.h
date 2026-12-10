#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
#include <atomic>
extern "C" {
#endif

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_bench_allocation_counts {
    uint64_t alloc_count;
    uint64_t free_count;
    uint64_t alloc_bytes;
    uint64_t free_bytes;
    uint64_t live_bytes;
    uint64_t peak_live_bytes;
} rasm_bench_allocation_counts;

// --- [STATE] ---------------------------------------------------------------------------

extern uint64_t rasm_bench_active_epoch;

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline uint64_t rasm_bench_tracking_epoch(void) {
#ifdef __cplusplus
    return std::atomic_ref{rasm_bench_active_epoch}.load();
#else
    return __atomic_load_n(&rasm_bench_active_epoch, __ATOMIC_SEQ_CST);
#endif
}

[[gnu::nothrow]] void rasm_bench_alloc_begin(void);
[[gnu::nothrow]] rasm_bench_allocation_counts rasm_bench_alloc_end(void);
[[gnu::nothrow]] void rasm_bench_record_alloc(size_t bytes, uint64_t epoch);
[[gnu::nothrow]] void rasm_bench_record_free(size_t bytes, uint64_t epoch);
[[gnu::nothrow]] void rasm_bench_record_realloc(size_t allocated_bytes, size_t released_bytes, bool allocated, bool released, uint64_t epoch);

#ifdef __cplusplus
}
#endif
