#pragma once

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [CONSTANTS] -----------------------------------------------------------------------

enum {
    rasm_bench_site_capacity = 8192,
    rasm_bench_stack_depth = 4,
};

// --- [MODELS] --------------------------------------------------------------------------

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

typedef struct rasm_bench_site {
    const void* _Nullable stack[rasm_bench_stack_depth];
    uint64_t count;
    uint64_t bytes;
} rasm_bench_site;

// --- [RECORDING] -----------------------------------------------------------------------

[[gnu::nothrow]] void rasm_bench_contended();
#ifdef __APPLE__
[[gnu::nothrow]] void rasm_bench_resizing(size_t size);
#elifdef __linux__
[[gnu::nothrow]] void rasm_bench_moved(size_t taken, size_t released);
#endif

// --- [READING] -------------------------------------------------------------------------

[[gnu::nothrow]] bool rasm_bench_ledger_hooked();
[[gnu::nothrow]] void rasm_bench_ledger_clear();
[[gnu::nothrow]] void rasm_bench_ledger_start();
[[gnu::nothrow]] void rasm_bench_ledger_stop();
[[gnu::nothrow]] rasm_bench_reading rasm_bench_ledger_read();
[[gnu::nothrow]] rasm_bench_site rasm_bench_ledger_site(size_t index);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
