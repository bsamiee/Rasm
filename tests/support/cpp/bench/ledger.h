#pragma once

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [CONSTANTS] -----------------------------------------------------------------------

enum { rasm_bench_site_capacity = 8192 };

// --- [MODELS] --------------------------------------------------------------------------

// Totals since the process started, `peak_bytes` standing above the live bytes of the last start, and NaN for an event the host counts nowhere
typedef struct rasm_bench_reading {
    double alloc_count;
    double alloc_bytes;
    double live_bytes;
    double peak_bytes;
    double lock_contention;
    double objc_retain;
    double objc_release;
    double objc_autorelease;
    double objc_msg_send;
} rasm_bench_reading;

// Index `rasm_bench_site_capacity` holds what no slot had room for, under no caller
typedef struct rasm_bench_site {
    const void* _Nullable caller;
    uint64_t count;
    uint64_t bytes;
} rasm_bench_site;

// --- [RECORDING] -----------------------------------------------------------------------

[[gnu::nothrow]] void rasm_bench_allocated(size_t size, const void* _Nullable caller);
[[gnu::nothrow]] void rasm_bench_freed(size_t size);
[[gnu::nothrow]] void rasm_bench_contended();
#ifdef __APPLE__
[[gnu::nothrow]] void rasm_bench_resizing(size_t size);
#endif

// --- [READING] -------------------------------------------------------------------------

[[gnu::nothrow]] void rasm_bench_ledger_clear();
[[gnu::nothrow]] void rasm_bench_ledger_start();
[[gnu::nothrow]] void rasm_bench_ledger_stop();
[[gnu::nothrow]] rasm_bench_reading rasm_bench_ledger_read();
[[gnu::nothrow]] rasm_bench_site rasm_bench_ledger_site(size_t index);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
