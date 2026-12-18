#pragma once

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
#define BENCH_NOEXCEPT noexcept
extern "C" {
#else
#define BENCH_NOEXCEPT
#endif

#ifdef __clang__
#define BENCH_NULLABLE _Nullable
#else
#define BENCH_NULLABLE
#endif

// --- [CONSTANTS] -----------------------------------------------------------------------

enum { bench_stack_depth = 4, bench_site_capacity = 8192 + 1 };

// --- [MODELS] --------------------------------------------------------------------------

typedef struct bench_reading {
    double alloc_count;
    double alloc_bytes;
    double live_bytes;
    double peak_bytes;
    double lock_contention;
    double objc_retain;
    double objc_release;
    double objc_autorelease;
    double objc_msg_send;
} bench_reading;

typedef struct bench_site {
    const void* BENCH_NULLABLE stack[bench_stack_depth];
    uint64_t count;
    uint64_t bytes;
} bench_site;

typedef struct bench_site_extent {
    size_t required;
    bool recording;
} bench_site_extent;

// --- [RECORDING] -----------------------------------------------------------------------

void bench_contended(void) BENCH_NOEXCEPT;
#ifdef __APPLE__
void bench_resizing(size_t size) BENCH_NOEXCEPT;
#elifdef __linux__
void bench_moved(size_t taken, size_t released) BENCH_NOEXCEPT;
#endif

// --- [READING] -------------------------------------------------------------------------

bool bench_ledger_hooked(void) BENCH_NOEXCEPT;
void bench_ledger_clear(void) BENCH_NOEXCEPT;
void bench_ledger_start(void) BENCH_NOEXCEPT;
void bench_ledger_stop(void) BENCH_NOEXCEPT;
bench_reading bench_ledger_read(void) BENCH_NOEXCEPT;
[[nodiscard]] bench_site_extent bench_ledger_copy_sites(bench_site* BENCH_NULLABLE output, size_t capacity) BENCH_NOEXCEPT;

#undef BENCH_NULLABLE
#undef BENCH_NOEXCEPT

#ifdef __cplusplus
}
#endif
