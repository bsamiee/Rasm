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

typedef int32_t rasm_rhino_gumball_scale_mode;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_gumball_frame {
    rasm_rhino_plane plane;
    rasm_rhino_vector scale_grip_distance;
    rasm_rhino_gumball_scale_mode scale_mode;
    uint32_t reserved;
} rasm_rhino_gumball_frame;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_gumball_frame_read(
    uint32_t document, const rasm_rhino_uuid* _Nullable objects, size_t object_count, const rasm_rhino_plane* _Nullable plane, rasm_rhino_gumball_frame* frame);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
