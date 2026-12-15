#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/values/records.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((flag_enum)) rasm_rhino_viewport_flags : uint32_t {
    rasm_rhino_viewport_flags_none = 0U,
    rasm_rhino_viewport_flags_objects = 1U << 0U,
    rasm_rhino_viewport_flags_level_of_detail = 1U << 1U,
    rasm_rhino_viewport_flags_samples = 1U << 2U,
    rasm_rhino_viewport_flags_model_pose = 1U << 3U,
    rasm_rhino_viewport_flags_marked_pose = 1U << 4U
} rasm_rhino_viewport_flags;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_viewport_settings {
    rasm_rhino_uuid viewport;
    const rasm_rhino_object* _Nullable objects;
    size_t object_count;
    rasm_rhino_xform model_pose;
    rasm_rhino_xform marked_pose;
    int32_t mark;
    uint32_t level_of_detail;
    int32_t samples;
    rasm_rhino_viewport_flags flags;
} rasm_rhino_viewport_settings;

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
