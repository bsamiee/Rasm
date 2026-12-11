#include "bench/interposer.h"

#if defined(__APPLE__) && !__has_feature(address_sanitizer) && !__has_feature(thread_sanitizer)

#include <AvailabilityMacros.h>
#include <malloc/_malloc.h>
#include <malloc/_malloc_type.h>
#include <malloc/malloc.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum Realloc_failure {
    retain_input,
    release_input,
} Realloc_failure;

// --- [INTERPOSITIONS] ------------------------------------------------------------------

#define RASM_INTERPOSE(fn) \
    static typeof(fn) bench_##fn; \
    static const struct { \
        typeof(&(fn)) replacement; \
        typeof(&(fn)) original; \
    } interpose_##fn __attribute__((used, section("__DATA,__interpose"))) = { \
        .replacement = bench_##fn, \
        .original = (fn), \
    }

RASM_INTERPOSE(malloc);
RASM_INTERPOSE(calloc);
RASM_INTERPOSE(valloc);
RASM_INTERPOSE(realloc);
RASM_INTERPOSE(reallocf);
RASM_INTERPOSE(aligned_alloc);
RASM_INTERPOSE(posix_memalign);
RASM_INTERPOSE(free);
RASM_INTERPOSE(malloc_zone_malloc);
RASM_INTERPOSE(malloc_zone_calloc);
RASM_INTERPOSE(malloc_zone_valloc);
RASM_INTERPOSE(malloc_zone_realloc);
RASM_INTERPOSE(malloc_zone_memalign);
RASM_INTERPOSE(malloc_zone_free);
RASM_INTERPOSE(malloc_zone_batch_malloc);
RASM_INTERPOSE(malloc_zone_batch_free);
#ifdef __MAC_26_0
RASM_INTERPOSE(malloc_zone_malloc_with_options);
RASM_INTERPOSE(malloc_type_zone_malloc_with_options);
#endif

#ifdef __MAC_14_0
RASM_INTERPOSE(malloc_type_malloc);
RASM_INTERPOSE(malloc_type_calloc);
RASM_INTERPOSE(malloc_type_valloc);
RASM_INTERPOSE(malloc_type_free);
RASM_INTERPOSE(malloc_type_realloc);
RASM_INTERPOSE(malloc_type_aligned_alloc);
RASM_INTERPOSE(malloc_type_posix_memalign);
RASM_INTERPOSE(malloc_type_zone_malloc);
RASM_INTERPOSE(malloc_type_zone_calloc);
RASM_INTERPOSE(malloc_type_zone_valloc);
RASM_INTERPOSE(malloc_type_zone_realloc);
RASM_INTERPOSE(malloc_type_zone_memalign);
RASM_INTERPOSE(malloc_type_zone_free);
#endif

#undef RASM_INTERPOSE

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline void record_allocated(const void* const block) {
    const uint64_t epoch = rasm_bench_tracking_epoch();
    if (block != nullptr && epoch != 0U) {
        rasm_bench_record_alloc(malloc_size(block), epoch);
    }
}

static inline void record_freed(const void* const pointer) {
    const uint64_t epoch = rasm_bench_tracking_epoch();
    if (pointer != nullptr && epoch != 0U) {
        rasm_bench_record_free(malloc_size(pointer), epoch);
    }
}

static inline void record_reallocated(void* const block, size_t prior_bytes, bool had_input, Realloc_failure failure, uint64_t epoch) {
    const bool allocated = block != nullptr;
    const bool released = (bool)(had_input && (allocated || failure == release_input));
    if (epoch != 0U && (allocated || released)) {
        rasm_bench_record_realloc(allocated ? malloc_size(block) : 0U, released ? prior_bytes : 0U, allocated, released, epoch);
    }
}

static inline void record_batch(void** const blocks, unsigned count, void (*const record)(size_t, uint64_t)) {
    const uint64_t epoch = count != 0U && blocks != nullptr ? rasm_bench_tracking_epoch() : 0U;
    if (epoch == 0U) {
        return;
    }
    for (unsigned index = 0U; index < count; ++index) {
#pragma clang unsafe_buffer_usage begin
        const void* const block = blocks[index];
#pragma clang unsafe_buffer_usage end
        if (block != nullptr) {
            record(malloc_size(block), epoch);
        }
    }
}

static void* bench_malloc(size_t size) {
    void* const block = interpose_malloc.original(size);
    record_allocated(block);
    return block;
}

static void* bench_calloc(size_t count, size_t size) {
    void* const block = interpose_calloc.original(count, size);
    record_allocated(block);
    return block;
}

static void* bench_valloc(size_t size) {
    void* const block = interpose_valloc.original(size);
    record_allocated(block);
    return block;
}

static void* bench_realloc(void* pointer, size_t size) {
    const uint64_t epoch = rasm_bench_tracking_epoch();
    const bool had_input = pointer != nullptr;
    const size_t prior_bytes = epoch != 0U && had_input ? malloc_size(pointer) : 0U;
    void* const block = interpose_realloc.original(pointer, size);
    record_reallocated(block, prior_bytes, had_input, retain_input, epoch);
    return block;
}

static void* bench_reallocf(void* pointer, size_t size) {
    const uint64_t epoch = rasm_bench_tracking_epoch();
    const bool had_input = pointer != nullptr;
    const size_t prior_bytes = epoch != 0U && had_input ? malloc_size(pointer) : 0U;
    void* const block = interpose_reallocf.original(pointer, size);
    record_reallocated(block, prior_bytes, had_input, release_input, epoch);
    return block;
}

static void* bench_aligned_alloc(size_t alignment, size_t size) {
    void* const block = interpose_aligned_alloc.original(alignment, size);
    record_allocated(block);
    return block;
}

static int bench_posix_memalign(void** memptr, size_t alignment, size_t size) {
    const int status = interpose_posix_memalign.original(memptr, alignment, size);
    if (status == 0 && memptr != nullptr) {
        record_allocated(*memptr);
    }
    return status;
}

static void bench_free(void* pointer) {
    record_freed(pointer);
    interpose_free.original(pointer);
}

static void* bench_malloc_zone_malloc(malloc_zone_t* zone, size_t size) {
    void* const block = interpose_malloc_zone_malloc.original(zone, size);
    record_allocated(block);
    return block;
}

static void* bench_malloc_zone_calloc(malloc_zone_t* zone, size_t count, size_t size) {
    void* const block = interpose_malloc_zone_calloc.original(zone, count, size);
    record_allocated(block);
    return block;
}

static void* bench_malloc_zone_valloc(malloc_zone_t* zone, size_t size) {
    void* const block = interpose_malloc_zone_valloc.original(zone, size);
    record_allocated(block);
    return block;
}

static void* bench_malloc_zone_realloc(malloc_zone_t* zone, void* pointer, size_t size) {
    const uint64_t epoch = rasm_bench_tracking_epoch();
    const bool had_input = pointer != nullptr;
    const size_t prior_bytes = epoch != 0U && had_input ? malloc_size(pointer) : 0U;
    void* const block = interpose_malloc_zone_realloc.original(zone, pointer, size);
    record_reallocated(block, prior_bytes, had_input, retain_input, epoch);
    return block;
}

static void* bench_malloc_zone_memalign(malloc_zone_t* zone, size_t alignment, size_t size) {
    void* const block = interpose_malloc_zone_memalign.original(zone, alignment, size);
    record_allocated(block);
    return block;
}

static void bench_malloc_zone_free(malloc_zone_t* zone, void* pointer) {
    record_freed(pointer);
    interpose_malloc_zone_free.original(zone, pointer);
}

static unsigned bench_malloc_zone_batch_malloc(malloc_zone_t* zone, size_t size, void** results, unsigned requested) {
    const unsigned count = interpose_malloc_zone_batch_malloc.original(zone, size, results, requested);
    record_batch(results, count, rasm_bench_record_alloc);
    return count;
}

static void bench_malloc_zone_batch_free(malloc_zone_t* zone, void** blocks, unsigned count) {
    record_batch(blocks, count, rasm_bench_record_free);
    interpose_malloc_zone_batch_free.original(zone, blocks, count);
}

#ifdef __MAC_26_0
static void* bench_malloc_zone_malloc_with_options(malloc_zone_t* zone, size_t alignment, size_t size, malloc_zone_malloc_options_t options) {
    void* const block = interpose_malloc_zone_malloc_with_options.original(zone, alignment, size, options);
    record_allocated(block);
    return block;
}

static void* bench_malloc_type_zone_malloc_with_options(malloc_zone_t* zone, size_t alignment, size_t size, malloc_type_id_t type_id, malloc_zone_malloc_options_t options) {
    void* const block = interpose_malloc_type_zone_malloc_with_options.original(zone, alignment, size, type_id, options);
    record_allocated(block);
    return block;
}
#endif

#ifdef __MAC_14_0

static void* bench_malloc_type_malloc(size_t size, malloc_type_id_t type_id) {
    void* const block = interpose_malloc_type_malloc.original(size, type_id);
    record_allocated(block);
    return block;
}

static void* bench_malloc_type_calloc(size_t count, size_t size, malloc_type_id_t type_id) {
    void* const block = interpose_malloc_type_calloc.original(count, size, type_id);
    record_allocated(block);
    return block;
}

static void bench_malloc_type_free(void* pointer, malloc_type_id_t type_id) {
    record_freed(pointer);
    interpose_malloc_type_free.original(pointer, type_id);
}

static void* bench_malloc_type_valloc(size_t size, malloc_type_id_t type_id) {
    void* const block = interpose_malloc_type_valloc.original(size, type_id);
    record_allocated(block);
    return block;
}

static void* bench_malloc_type_realloc(void* pointer, size_t size, malloc_type_id_t type_id) {
    const uint64_t epoch = rasm_bench_tracking_epoch();
    const bool had_input = pointer != nullptr;
    const size_t prior_bytes = epoch != 0U && had_input ? malloc_size(pointer) : 0U;
    void* const block = interpose_malloc_type_realloc.original(pointer, size, type_id);
    record_reallocated(block, prior_bytes, had_input, retain_input, epoch);
    return block;
}

static void* bench_malloc_type_aligned_alloc(size_t alignment, size_t size, malloc_type_id_t type_id) {
    void* const block = interpose_malloc_type_aligned_alloc.original(alignment, size, type_id);
    record_allocated(block);
    return block;
}

static int bench_malloc_type_posix_memalign(void** memptr, size_t alignment, size_t size, malloc_type_id_t type_id) {
    const int status = interpose_malloc_type_posix_memalign.original(memptr, alignment, size, type_id);
    if (status == 0 && memptr != nullptr) {
        record_allocated(*memptr);
    }
    return status;
}

static void* bench_malloc_type_zone_malloc(malloc_zone_t* zone, size_t size, malloc_type_id_t type_id) {
    void* const block = interpose_malloc_type_zone_malloc.original(zone, size, type_id);
    record_allocated(block);
    return block;
}

static void* bench_malloc_type_zone_calloc(malloc_zone_t* zone, size_t count, size_t size, malloc_type_id_t type_id) {
    void* const block = interpose_malloc_type_zone_calloc.original(zone, count, size, type_id);
    record_allocated(block);
    return block;
}

static void* bench_malloc_type_zone_valloc(malloc_zone_t* zone, size_t size, malloc_type_id_t type_id) {
    void* const block = interpose_malloc_type_zone_valloc.original(zone, size, type_id);
    record_allocated(block);
    return block;
}

static void* bench_malloc_type_zone_realloc(malloc_zone_t* zone, void* pointer, size_t size, malloc_type_id_t type_id) {
    const uint64_t epoch = rasm_bench_tracking_epoch();
    const bool had_input = pointer != nullptr;
    const size_t prior_bytes = epoch != 0U && had_input ? malloc_size(pointer) : 0U;
    void* const block = interpose_malloc_type_zone_realloc.original(zone, pointer, size, type_id);
    record_reallocated(block, prior_bytes, had_input, retain_input, epoch);
    return block;
}

static void bench_malloc_type_zone_free(malloc_zone_t* zone, void* pointer, malloc_type_id_t type_id) {
    record_freed(pointer);
    interpose_malloc_type_zone_free.original(zone, pointer, type_id);
}

static void* bench_malloc_type_zone_memalign(malloc_zone_t* zone, size_t alignment, size_t size, malloc_type_id_t type_id) {
    void* const block = interpose_malloc_type_zone_memalign.original(zone, alignment, size, type_id);
    record_allocated(block);
    return block;
}

#endif

#else

typedef int Rasm_bench_interposer_stub;

#endif
