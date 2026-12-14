#include <errno.h>
#include <malloc.h>
#include <pthread.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>

#include "bench/interposer.h"

// --- [LINKAGE] -------------------------------------------------------------------------

#define INTERCEPT(symbol) \
    typeof(symbol) system_##symbol __asm__("__real_" #symbol); \
    typeof(symbol) track_##symbol __asm__("__wrap_" #symbol)

INTERCEPT(malloc);
INTERCEPT(calloc);
INTERCEPT(realloc);
INTERCEPT(aligned_alloc);
INTERCEPT(posix_memalign);
INTERCEPT(free);
INTERCEPT(pthread_mutex_lock);

// --- [OPERATIONS] ----------------------------------------------------------------------

static void* _Nullable allocated(void* _Nullable block, const void* caller) {
    const uint64_t epoch = rasm_bench_tracking_epoch();
    const int saved = errno;
    epoch != 0U && block != nullptr ? rasm_bench_record_alloc(malloc_usable_size(block), epoch, caller) : (void)0;
    errno = saved;
    return block;
}

void* _Nullable track_malloc(size_t size) { return allocated(system_malloc(size), __builtin_return_address(0)); }

void* _Nullable track_calloc(size_t count, size_t size) { return allocated(system_calloc(count, size), __builtin_return_address(0)); }

void* _Nullable track_aligned_alloc(size_t alignment, size_t size) { return allocated(system_aligned_alloc(alignment, size), __builtin_return_address(0)); }

int track_posix_memalign(void* _Nullable* _Nonnull block, size_t alignment, size_t size) {
    const int status = system_posix_memalign(block, alignment, size);
    (void)allocated(status == 0 ? *block : nullptr, __builtin_return_address(0));
    return status;
}

void* _Nullable track_realloc(void* _Nullable block, size_t size) {
    const uint64_t epoch = rasm_bench_tracking_epoch();
    const size_t previous = epoch != 0U && block != nullptr ? malloc_usable_size(block) : 0U;
    void* const next = system_realloc(block, size);
    previous != 0U && (next != nullptr || size == 0U) ? rasm_bench_record_free(previous, epoch, __builtin_return_address(0)) : (void)0;
    return allocated(next, __builtin_return_address(0));
}

void track_free(void* _Nullable block) {
    const uint64_t epoch = rasm_bench_tracking_epoch();
    const int saved = errno;
    epoch != 0U && block != nullptr ? rasm_bench_record_free(malloc_usable_size(block), epoch, __builtin_return_address(0)) : (void)0;
    errno = saved;
    system_free(block);
}

int track_pthread_mutex_lock(pthread_mutex_t* mutex) {
    const uint64_t epoch = rasm_bench_tracking_epoch();
    const int status = epoch == 0U ? EBUSY : pthread_mutex_trylock(mutex);
    epoch != 0U && status == EBUSY ? rasm_bench_record_event(rasm_bench_lock_contention, epoch) : (void)0;
    return status == EBUSY ? system_pthread_mutex_lock(mutex) : status;
}
