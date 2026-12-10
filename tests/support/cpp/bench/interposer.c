#include "bench/interposer.h"

#if defined(__APPLE__) && !__has_feature(address_sanitizer) && !__has_feature(thread_sanitizer)

#include <AvailabilityMacros.h>
#include <malloc/_malloc.h>
#include <malloc/_malloc_type.h>
#include <malloc/malloc.h>
#include <stddef.h>
#include <stdlib.h>

// --- [OPERATIONS] ----------------------------------------------------------------------

static void* bench_malloc(size_t size) {
    void* const block = malloc(size);
    if (block != nullptr && rasm_bench_tracking_active()) {
        rasm_bench_record_alloc(size);
    }
    return block;
}

static void* bench_calloc(size_t count, size_t size) {
    void* const block = calloc(count, size);
    if (block != nullptr && rasm_bench_tracking_active()) {
        rasm_bench_record_alloc(count * size);
    }
    return block;
}

static void* bench_realloc(void* pointer, size_t size) {
    const bool active = rasm_bench_tracking_active();
    const size_t prior_bytes = active && pointer != nullptr ? malloc_size(pointer) : 0U;
    void* const block = realloc(pointer, size);
    if (block != nullptr && active) {
        if (pointer != nullptr) {
            rasm_bench_record_free(prior_bytes);
        }
        rasm_bench_record_alloc(size);
    }
    return block;
}

static void* bench_aligned_alloc(size_t alignment, size_t size) {
    void* const block = aligned_alloc(alignment, size);
    if (block != nullptr && rasm_bench_tracking_active()) {
        rasm_bench_record_alloc(size);
    }
    return block;
}

static int bench_posix_memalign(void** memptr, size_t alignment, size_t size) {
    const int status = posix_memalign(memptr, alignment, size);
    if (status == 0 && memptr != nullptr && *memptr != nullptr && rasm_bench_tracking_active()) {
        rasm_bench_record_alloc(size);
    }
    return status;
}

static void bench_free(void* pointer) {
    if (pointer != nullptr && rasm_bench_tracking_active()) {
        rasm_bench_record_free(malloc_size(pointer));
    }
    free(pointer);
}

#ifdef __MAC_14_0

static void* bench_malloc_type_malloc(size_t size, malloc_type_id_t type_id) {
    void* const block = malloc_type_malloc(size, type_id);
    if (block != nullptr && rasm_bench_tracking_active()) {
        rasm_bench_record_alloc(size);
    }
    return block;
}

static void* bench_malloc_type_calloc(size_t count, size_t size, malloc_type_id_t type_id) {
    void* const block = malloc_type_calloc(count, size, type_id);
    if (block != nullptr && rasm_bench_tracking_active()) {
        rasm_bench_record_alloc(count * size);
    }
    return block;
}

static void* bench_malloc_type_realloc(void* pointer, size_t size, malloc_type_id_t type_id) {
    const bool active = rasm_bench_tracking_active();
    const size_t prior_bytes = active && pointer != nullptr ? malloc_size(pointer) : 0U;
    void* const block = malloc_type_realloc(pointer, size, type_id);
    if (block != nullptr && active) {
        if (pointer != nullptr) {
            rasm_bench_record_free(prior_bytes);
        }
        rasm_bench_record_alloc(size);
    }
    return block;
}

static void* bench_malloc_type_aligned_alloc(size_t alignment, size_t size, malloc_type_id_t type_id) {
    void* const block = malloc_type_aligned_alloc(alignment, size, type_id);
    if (block != nullptr && rasm_bench_tracking_active()) {
        rasm_bench_record_alloc(size);
    }
    return block;
}

static int bench_malloc_type_posix_memalign(void** memptr, size_t alignment, size_t size, malloc_type_id_t type_id) {
    const int status = malloc_type_posix_memalign(memptr, alignment, size, type_id);
    if (status == 0 && memptr != nullptr && *memptr != nullptr && rasm_bench_tracking_active()) {
        rasm_bench_record_alloc(size);
    }
    return status;
}

#endif

// --- [COMPOSITION] ---------------------------------------------------------------------

static const struct {
    typeof(&malloc) replacement;
    typeof(&malloc) original;
} interpose_malloc __attribute__((used, section("__DATA,__interpose"))) = {.replacement = bench_malloc, .original = malloc};

static const struct {
    typeof(&calloc) replacement;
    typeof(&calloc) original;
} interpose_calloc __attribute__((used, section("__DATA,__interpose"))) = {.replacement = bench_calloc, .original = calloc};

static const struct {
    typeof(&realloc) replacement;
    typeof(&realloc) original;
} interpose_realloc __attribute__((used, section("__DATA,__interpose"))) = {.replacement = bench_realloc, .original = realloc};

static const struct {
    typeof(&aligned_alloc) replacement;
    typeof(&aligned_alloc) original;
} interpose_aligned_alloc __attribute__((used, section("__DATA,__interpose"))) = {.replacement = bench_aligned_alloc, .original = aligned_alloc};

static const struct {
    typeof(&posix_memalign) replacement;
    typeof(&posix_memalign) original;
} interpose_posix_memalign __attribute__((used, section("__DATA,__interpose"))) = {.replacement = bench_posix_memalign, .original = posix_memalign};

static const struct {
    typeof(&free) replacement;
    typeof(&free) original;
} interpose_free __attribute__((used, section("__DATA,__interpose"))) = {.replacement = bench_free, .original = free};

#ifdef __MAC_14_0

static const struct {
    typeof(&malloc_type_malloc) replacement;
    typeof(&malloc_type_malloc) original;
} interpose_malloc_type_malloc __attribute__((used, section("__DATA,__interpose"))) = {.replacement = bench_malloc_type_malloc, .original = malloc_type_malloc};

static const struct {
    typeof(&malloc_type_calloc) replacement;
    typeof(&malloc_type_calloc) original;
} interpose_malloc_type_calloc __attribute__((used, section("__DATA,__interpose"))) = {.replacement = bench_malloc_type_calloc, .original = malloc_type_calloc};

static const struct {
    typeof(&malloc_type_realloc) replacement;
    typeof(&malloc_type_realloc) original;
} interpose_malloc_type_realloc __attribute__((used, section("__DATA,__interpose"))) = {.replacement = bench_malloc_type_realloc, .original = malloc_type_realloc};

static const struct {
    typeof(&malloc_type_aligned_alloc) replacement;
    typeof(&malloc_type_aligned_alloc) original;
} interpose_malloc_type_aligned_alloc __attribute__((used, section("__DATA,__interpose"))) = {.replacement = bench_malloc_type_aligned_alloc, .original = malloc_type_aligned_alloc};

static const struct {
    typeof(&malloc_type_posix_memalign) replacement;
    typeof(&malloc_type_posix_memalign) original;
} interpose_malloc_type_posix_memalign __attribute__((used, section("__DATA,__interpose"))) = {.replacement = bench_malloc_type_posix_memalign, .original = malloc_type_posix_memalign};

#endif

#else

typedef int Rasm_bench_interposer_stub;

#endif
