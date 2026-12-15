#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/values/errors.h"
#include "rhino/values/records.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum rasm_rhino_overlap_mode : uint32_t { rasm_rhino_overlap_mode_whole_curves, rasm_rhino_overlap_mode_segments, rasm_rhino_overlap_mode_partial } rasm_rhino_overlap_mode;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_overlap {
    rasm_rhino_plane plane;
    double tolerance;
    const void* _Nullable locked;
    rasm_rhino_overlap_mode mode;
    bool locked_alone;
    uint8_t reserved[3];
    rasm_rhino_cancellation cancellation;
} rasm_rhino_overlap;

typedef struct rasm_rhino_overlap_fate {
    const rasm_rhino_component_index* _Nullable segments;
    size_t segment_count;
    void* _Nullable replacement;
    int32_t object;
    bool entire;
    uint8_t reserved[3];
} rasm_rhino_overlap_fate;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_overlaps_read(const void* geometries, const rasm_rhino_overlap* options, rasm_rhino_rows fates);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
