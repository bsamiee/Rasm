#include <errno.h>
#include <malloc.h>
#include <pthread.h>
#include <stdbit.h>
#include <stdckdint.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <time.h>
#include <unistd.h>

#include "bench/ledger.h"

// --- [LINKAGE] -------------------------------------------------------------------------

#pragma clang assume_nonnull begin

extern void* _Nullable system_malloc(size_t size) __asm__("__libc_malloc");
extern void* _Nullable system_calloc(size_t count, size_t size) __asm__("__libc_calloc");
extern void* _Nullable system_realloc(void* _Nullable block, size_t size) __asm__("__libc_realloc");
extern void* _Nullable system_memalign(size_t alignment, size_t size) __asm__("__libc_memalign");
extern void system_free(void* _Nullable block) __asm__("__libc_free");

// --- [OPERATIONS] ----------------------------------------------------------------------

static void* _Nullable allocated(void* _Nullable block) {
    rasm_bench_moved(malloc_usable_size(block), 0U);
    return block;
}

void* _Nullable malloc(size_t size) { return allocated(system_malloc(size)); }

void* _Nullable calloc(size_t count, size_t size) { return allocated(system_calloc(count, size)); }

void* _Nullable memalign(size_t alignment, size_t size) { return allocated(system_memalign(alignment, size)); }

void* _Nullable aligned_alloc(size_t alignment, size_t size) { return allocated(system_memalign(alignment, size)); }

void* _Nullable valloc(size_t size) { return memalign((size_t)sysconf(_SC_PAGESIZE), size); }

void* _Nullable pvalloc(size_t size) {
    const size_t page = (size_t)sysconf(_SC_PAGESIZE);
    return memalign(page, (size + page - 1U) / page * page);
}

int posix_memalign(void* _Nullable* _Nonnull block, size_t alignment, size_t size) {
    const bool valid = alignment % sizeof(void*) == 0U && stdc_has_single_bit(alignment);
    void* const aligned = valid ? allocated(system_memalign(alignment, size)) : nullptr;
    *block = aligned != nullptr ? aligned : *block;
    return !valid ? EINVAL : aligned != nullptr ? 0 : ENOMEM;
}

void* _Nullable realloc(void* _Nullable block, size_t size) {
    const size_t previous = malloc_usable_size(block);
    void* const next = system_realloc(block, size);
    rasm_bench_moved(malloc_usable_size(next), next != nullptr || size == 0U ? previous : 0U);
    return next;
}

void* _Nullable reallocarray(void* _Nullable block, size_t count, size_t size) {
    size_t bytes = 0U;
    const bool overflows = ckd_mul(&bytes, count, size);
    errno = overflows ? ENOMEM : errno;
    return overflows ? nullptr : realloc(block, bytes);
}

void free(void* _Nullable block) {
    rasm_bench_moved(0U, malloc_usable_size(block));
    system_free(block);
}

static int wait_mutex(pthread_mutex_t* mutex) {
    rasm_bench_contended();
    return pthread_mutex_clocklock(mutex, CLOCK_MONOTONIC, &(const struct timespec){.tv_sec = INT32_MAX});
}

int pthread_mutex_lock(pthread_mutex_t* mutex) {
    const int status = pthread_mutex_trylock(mutex);
    return status == EBUSY ? wait_mutex(mutex) : status;
}

#pragma clang assume_nonnull end
