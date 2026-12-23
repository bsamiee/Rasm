#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/values/errors.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct rhino_undo_result {
    size_t remaining_bytes;
    int32_t records_removed;
    uint32_t reserved;
} rhino_undo_result;

typedef struct rhino_undo_stats {
    uint64_t memory_bytes;
    uint32_t record_count;
    uint32_t reserved;
} rhino_undo_stats;

typedef struct rhino_sha1 {
    uint8_t bytes[20];
} rhino_sha1;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rhino_status rhino_undo_cull(uint32_t document, uint32_t minimum, size_t budget, rhino_undo_result* result);

[[gnu::nothrow]] rhino_status rhino_undo_stats_read(uint32_t document, rhino_undo_stats* stats);

[[gnu::nothrow]] rhino_status rhino_attributes_same(const void* lhs, const void* rhs, bool* same);

[[gnu::nothrow]] rhino_status rhino_attributes_crc(const void* attributes, uint32_t seed, uint32_t* crc);

[[gnu::nothrow]] rhino_status rhino_dimstyle_hash_read(const void* dimstyle, rhino_sha1* hash);

[[gnu::nothrow]] rhino_status rhino_hatchpattern_same(const void* lhs, const void* rhs, bool* same);

[[gnu::nothrow]] rhino_status rhino_hatch_loop_count(const void* hatch, int32_t* count);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
