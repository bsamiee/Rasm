#pragma once

#include <stdint.h>

#include "rhino/interactive/lists/motions.h"
#include "rhino/interactive/lists/scalars.h"
#include "rhino/values/records.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum rasm_rhino_frame_kind : uint32_t { rasm_rhino_frame_kind_model, rasm_rhino_frame_kind_sized, rasm_rhino_frame_kind_facing } rasm_rhino_frame_kind;

typedef enum __attribute__((flag_enum)) rasm_rhino_part_flags : uint32_t { rasm_rhino_part_flags_none = 0U, rasm_rhino_part_flags_disabled = 1U << 0U } rasm_rhino_part_flags;

// --- [MODELS] --------------------------------------------------------------------------

#pragma clang diagnostic push
#pragma clang diagnostic error "-Wpadded"

typedef struct rasm_rhino_part {
    rasm_rhino_plane frame;
    rasm_rhino_place origin;
    rasm_rhino_place repeat_offset;
    rasm_rhino_scalar shown;
    rasm_rhino_scalar repeat;
    rasm_rhino_scalar repeat_rotation;
    rasm_rhino_input input;
    rasm_rhino_range primitives;
    rasm_rhino_range motions;
    rasm_rhino_range readout;
    rasm_rhino_range tooltip;
    rasm_rhino_range step;
    rasm_rhino_range secondary;
    uint32_t group;
    uint32_t style;
    uint32_t readout_style;
    rasm_rhino_frame_kind frame_kind;
    rasm_rhino_part_flags flags;
    uint32_t reserved;
} rasm_rhino_part;

#pragma clang diagnostic pop

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
