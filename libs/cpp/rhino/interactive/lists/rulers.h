#pragma once

#include <stdint.h>

#include "rhino/interactive/lists/scalars.h"
#include "rhino/values/records.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((flag_enum)) rasm_rhino_ruler_flags : uint32_t {
    rasm_rhino_ruler_flags_none = 0U,
    rasm_rhino_ruler_flags_labels = 1U << 0U,
    rasm_rhino_ruler_flags_left = 1U << 1U,
    rasm_rhino_ruler_flags_right = 1U << 2U,
    rasm_rhino_ruler_flags_faces_normal = 1U << 3U,
    rasm_rhino_ruler_flags_faces_plane = 1U << 4U,
    rasm_rhino_ruler_flags_aligned_labels = 1U << 5U,
    rasm_rhino_ruler_flags_snaps = 1U << 6U
} rasm_rhino_ruler_flags;

// --- [MODELS] --------------------------------------------------------------------------

#pragma clang diagnostic push
#pragma clang diagnostic error "-Wpadded"

typedef struct rasm_rhino_graduation {
    double step;
    rasm_rhino_range marks;
    uint32_t divisions;
    uint32_t format;
} rasm_rhino_graduation;

typedef struct rasm_rhino_ruler {
    rasm_rhino_plane plane;
    rasm_rhino_scalar drawn_from;
    rasm_rhino_scalar drawn_to;
    rasm_rhino_range graduations;
    double spacing;
    double major;
    double medium;
    double minor;
    uint32_t rail;
    uint32_t label_style;
    rasm_rhino_ruler_flags flags;
    uint32_t reserved;
} rasm_rhino_ruler;

#pragma clang diagnostic pop

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
