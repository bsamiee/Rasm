#include <errno.h>
#include <malloc.h>
#include <pthread.h>
#include <stdbit.h>
#include <stddef.h>
#include <stdlib.h>

#include "bench/ledger.h"

// --- [LINKAGE] -------------------------------------------------------------------------

#pragma clang assume_nonnull begin

extern void* _Nullable system_malloc(size_t size) __asm__("__libc_malloc");
extern void* _Nullable system_calloc(size_t count, size_t size) __asm__("__libc_calloc");
extern void* _Nullable system_realloc(void* _Nullable block, size_t size) __asm__("__libc_realloc");
extern void* _Nullable system_memalign(size_t alignment, size_t size) __asm__("__libc_memalign");
extern void* _Nullable system_valloc(size_t size) __asm__("__libc_valloc");
extern void* _Nullable system_pvalloc(size_t size) __asm__("__libc_pvalloc");
extern void system_free(void* _Nullable block) __asm__("__libc_free");

extern int system_mutex_lock(pthread_mutex_t* mutex);
#if defined(__aarch64__)
__asm__(".symver system_mutex_lock, __pthread_mutex_lock@GLIBC_2.17");
#elif defined(__x86_64__) && !defined(__ILP32__)
__asm__(".symver system_mutex_lock, __pthread_mutex_lock@GLIBC_2.2.5");
#else
#error Unsupported glibc mutex ABI
#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

static void record_movement(void* _Nullable taken, size_t released) {
    if (taken != nullptr || released != 0U) {
        int* const error = &errno;
        const int saved = *error;
        bench_moved(taken != nullptr ? malloc_usable_size(taken) : 0U, released);
        *error = saved;
    }
}

static void* _Nullable allocated(void* _Nullable block) {
    record_movement(block, 0U);
    return block;
}

[[gnu::visibility("default")]] void* _Nullable malloc(size_t size) { return allocated(system_malloc(size)); }

[[gnu::visibility("default")]] void* _Nullable calloc(size_t count, size_t size) { return allocated(system_calloc(count, size)); }

[[gnu::visibility("default")]] void* _Nullable memalign(size_t alignment, size_t size) { return allocated(system_memalign(alignment, size)); }

[[gnu::visibility("default")]] void* _Nullable aligned_alloc(size_t alignment, size_t size) {
    if (!stdc_has_single_bit(alignment)) {
        errno = EINVAL;
        return nullptr;
    }
    return allocated(system_memalign(alignment, size));
}

[[gnu::visibility("default")]] void* _Nullable valloc(size_t size) { return allocated(system_valloc(size)); }

[[gnu::visibility("default")]] void* _Nullable pvalloc(size_t size) { return allocated(system_pvalloc(size)); }

[[gnu::visibility("default")]] int posix_memalign(void* _Nullable* _Nonnull block, size_t alignment, size_t size) {
    if (alignment < sizeof(void*) || !stdc_has_single_bit(alignment)) {
        return EINVAL;
    }
    void* const aligned = system_memalign(alignment, size);
    if (aligned == nullptr) {
        return ENOMEM;
    }
    *block = allocated(aligned);
    return 0;
}

[[gnu::visibility("default")]] void* _Nullable realloc(void* _Nullable block, size_t size) {
    const size_t previous = block != nullptr ? malloc_usable_size(block) : 0U;
    void* const next = system_realloc(block, size);
    record_movement(next, next != nullptr || size == 0U ? previous : 0U);
    return next;
}

[[gnu::visibility("default")]] void free(void* _Nullable block) {
    if (block != nullptr) {
        record_movement(nullptr, malloc_usable_size(block));
        system_free(block);
    }
}

[[gnu::visibility("default")]] int pthread_mutex_lock(pthread_mutex_t* mutex) {
    constexpr unsigned int shared = 1U << 7U;
    const unsigned int kind = (unsigned int)__atomic_load_n(&mutex->__data.__kind, __ATOMIC_RELAXED);
    if ((kind & ~shared) > PTHREAD_MUTEX_ADAPTIVE_NP) {
        return system_mutex_lock(mutex);
    }
    const int status = pthread_mutex_trylock(mutex);
    if (status != EBUSY) {
        return status;
    }
    const int acquired = system_mutex_lock(mutex);
    if (acquired == 0) {
        int* const error = &errno;
        const int saved = *error;
        bench_contended();
        *error = saved;
    }
    return acquired;
}

#pragma clang assume_nonnull end
