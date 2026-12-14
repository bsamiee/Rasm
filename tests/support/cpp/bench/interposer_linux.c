#include <errno.h>
#include <malloc.h>
#include <pthread.h>
#include <stdbit.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <time.h>

#include "bench/ledger.h"

// --- [LINKAGE] -------------------------------------------------------------------------

#pragma clang assume_nonnull begin

extern void* _Nullable system_malloc(size_t size) __asm__("__libc_malloc");
extern void* _Nullable system_calloc(size_t count, size_t size) __asm__("__libc_calloc");
extern void* _Nullable system_realloc(void* _Nullable block, size_t size) __asm__("__libc_realloc");
extern void* _Nullable system_memalign(size_t alignment, size_t size) __asm__("__libc_memalign");
extern void system_free(void* _Nullable block) __asm__("__libc_free");

// --- [OPERATIONS] ----------------------------------------------------------------------

static void* _Nullable allocated(void* _Nullable block, const void* _Nullable caller) {
    block != nullptr ? rasm_bench_allocated(malloc_usable_size(block), caller) : (void)0;
    return block;
}

void* _Nullable malloc(size_t size) { return allocated(system_malloc(size), __builtin_return_address(0)); }

void* _Nullable calloc(size_t count, size_t size) { return allocated(system_calloc(count, size), __builtin_return_address(0)); }

void* _Nullable memalign(size_t alignment, size_t size) { return allocated(system_memalign(alignment, size), __builtin_return_address(0)); }

void* _Nullable aligned_alloc(size_t alignment, size_t size) { return allocated(system_memalign(alignment, size), __builtin_return_address(0)); }

int posix_memalign(void* _Nullable* _Nonnull block, size_t alignment, size_t size) {
    const bool valid = alignment % sizeof(void*) == 0U && stdc_has_single_bit(alignment);
    void* const aligned = valid ? allocated(system_memalign(alignment, size), __builtin_return_address(0)) : nullptr;
    *block = aligned != nullptr ? aligned : *block;
    return !valid ? EINVAL : aligned != nullptr ? 0 : ENOMEM;
}

void* _Nullable realloc(void* _Nullable block, size_t size) {
    const size_t previous = malloc_usable_size(block);
    void* const next = system_realloc(block, size);
    next != nullptr || size == 0U ? rasm_bench_freed(previous) : (void)0;
    return allocated(next, __builtin_return_address(0));
}

void free(void* _Nullable block) {
    rasm_bench_freed(malloc_usable_size(block));
    system_free(block);
}

// A deadline past every run stands for none, as a preloaded `pthread_mutex_lock` hides the one it replaces
int pthread_mutex_lock(pthread_mutex_t* mutex) {
    const int status = pthread_mutex_trylock(mutex);
    status == EBUSY ? rasm_bench_contended() : (void)0;
    return status == EBUSY ? pthread_mutex_clocklock(mutex, CLOCK_MONOTONIC, &(const struct timespec){.tv_sec = INT32_MAX}) : status;
}

#pragma clang assume_nonnull end
