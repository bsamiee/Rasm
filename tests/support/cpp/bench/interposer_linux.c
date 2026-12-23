#include <errno.h>
#include <malloc.h>
#include <pthread.h>
#include <stdbit.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>

#include "bench/trace.hpp"

#pragma clang assume_nonnull begin

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ALLOCATIONS]

extern void* _Nullable system_malloc(size_t size) __asm__("__libc_malloc");
extern void* _Nullable system_calloc(size_t count, size_t size) __asm__("__libc_calloc");
extern void* _Nullable system_memalign(size_t alignment, size_t size) __asm__("__libc_memalign");
extern void* _Nullable system_valloc(size_t size) __asm__("__libc_valloc");
extern void* _Nullable system_pvalloc(size_t size) __asm__("__libc_pvalloc");
extern void* _Nullable system_realloc(void* _Nullable block, size_t size) __asm__("__libc_realloc");
extern void system_free(void* _Nullable block) __asm__("__libc_free");

static void* _Nullable observe_movement(void* _Nullable taken, size_t released, uint64_t interval) {
    int* const error = &errno;
    const int saved = *error;
    bench_moved(interval, taken, released);
    *error = saved;
    return taken;
}

static void* _Nullable record_movement(void* _Nullable taken, size_t released, uint64_t interval) {
    return interval != 0U && (taken != nullptr || released != 0U) ? observe_movement(taken, released, interval) : taken;
}

static void* _Nullable allocated(void* _Nullable block) { return record_movement(block, 0U, block != nullptr ? bench_trace_interval() : 0U); }

void* _Nullable malloc(size_t size) { return allocated(system_malloc(size)); }

void* _Nullable calloc(size_t count, size_t size) { return allocated(system_calloc(count, size)); }

void* _Nullable aligned_alloc(size_t alignment, size_t size) { return stdc_has_single_bit(alignment) ? allocated(system_memalign(alignment, size)) : ((void)(errno = EINVAL), nullptr); }

void* _Nullable memalign(size_t alignment, size_t size) { return allocated(system_memalign(alignment, size)); }

int posix_memalign(void* _Nullable* _Nonnull block, size_t alignment, size_t size) {
    const bool valid = alignment >= sizeof(void*) && stdc_has_single_bit(alignment);
    void* const aligned = valid ? system_memalign(alignment, size) : nullptr;
    const int failure = valid ? ENOMEM : EINVAL;
    return aligned != nullptr ? ((void)(*block = allocated(aligned)), 0) : failure;
}

void* _Nullable valloc(size_t size) { return allocated(system_valloc(size)); }

void* _Nullable pvalloc(size_t size) { return allocated(system_pvalloc(size)); }

void* _Nullable realloc(void* _Nullable block, size_t size) {
    const uint64_t interval = bench_trace_interval();
    const size_t previous = interval != 0U && block != nullptr ? malloc_usable_size(block) : 0U;
    void* const next = system_realloc(block, size);
    return record_movement(next, next != nullptr || size == 0U ? previous : 0U, interval);
}

void free(void* _Nullable block) {
    const uint64_t interval = block != nullptr ? bench_trace_interval() : 0U;
    const size_t released = interval != 0U ? malloc_usable_size(block) : 0U;
    (void)record_movement(nullptr, released, interval);
    system_free(block);
}

// --- [CONTENTION]

extern int system_mutex_lock(pthread_mutex_t* mutex);
#if defined(__aarch64__)
__asm__(".symver system_mutex_lock, __pthread_mutex_lock@GLIBC_2.17");
#elif defined(__x86_64__) && !defined(__ILP32__)
__asm__(".symver system_mutex_lock, __pthread_mutex_lock@GLIBC_2.2.5");
#else
#error Unsupported glibc mutex ABI
#endif

static int record_contention(uint64_t interval) {
    int* const error = &errno;
    const int saved = *error;
    bench_trace_contended(interval);
    *error = saved;
    return 0;
}

int pthread_mutex_lock(pthread_mutex_t* mutex) {
    constexpr unsigned int shared = 1U << 7U;
    const uint64_t interval = bench_trace_interval();
    const bool probe = interval != 0U && ((unsigned int)__atomic_load_n(&mutex->__data.__kind, __ATOMIC_RELAXED) & ~shared) <= PTHREAD_MUTEX_ADAPTIVE_NP;
    const int status = probe ? pthread_mutex_trylock(mutex) : system_mutex_lock(mutex);
    const bool contended = probe && status == EBUSY;
    const int acquired = contended ? system_mutex_lock(mutex) : status;
    return contended && acquired == 0 ? record_contention(interval) : acquired;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

static constexpr char interposer_marker = 0;

static void register_interposer(void) { bench_register_interposer(&interposer_marker); }

[[gnu::section(".init_array"), gnu::used]] static void (*const registration)(void) = register_interposer;

#pragma clang assume_nonnull end
