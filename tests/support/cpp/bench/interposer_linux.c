#include <errno.h>
#include <malloc.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>

#include "bench/interposer.h"

// --- [LINKAGE] -------------------------------------------------------------------------

typeof(malloc) system_allocate __asm__("__real_malloc");
typeof(aligned_alloc) system_allocate_aligned __asm__("__real_aligned_alloc");
typeof(free) system_release __asm__("__real_free");

extern void* _Nullable track_allocate(size_t size) __asm__("__wrap_malloc");
extern void* _Nullable track_allocate_aligned(size_t alignment, size_t size) __asm__("__wrap_aligned_alloc");
extern void track_release(void* _Nullable block) __asm__("__wrap_free");

// --- [OPERATIONS] ----------------------------------------------------------------------

static void record_block(void* const _Nullable block, void (*const record)(size_t, uint64_t)) {
    const uint64_t epoch = block != nullptr ? rasm_bench_tracking_epoch() : 0;
    if (epoch != 0) {
        const int saved = errno;
        record(malloc_usable_size(block), epoch);
        errno = saved;
    }
}

void* _Nullable track_allocate(size_t size) {
    void* const block = system_allocate(size);
    record_block(block, rasm_bench_record_alloc);
    return block;
}

void* _Nullable track_allocate_aligned(size_t alignment, size_t size) {
    void* const block = system_allocate_aligned(alignment, size);
    record_block(block, rasm_bench_record_alloc);
    return block;
}

void track_release(void* const _Nullable block) {
    record_block(block, rasm_bench_record_free);
    system_release(block);
}
