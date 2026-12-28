#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/values/errors.h"
#include "rhino/values/geometry.h"
#include "rhino/values/identities.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((flag_enum)) rhino_viewport_flags : uint32_t {
    rhino_viewport_flags_none = 0U,
    rhino_viewport_flags_objects = 1U << 0U,
    rhino_viewport_flags_level_of_detail = 1U << 1U,
    rhino_viewport_flags_samples = 1U << 2U,
    rhino_viewport_flags_model_pose = 1U << 3U,
    rhino_viewport_flags_marked_pose = 1U << 4U,
    rhino_viewport_flags_frame_rate = 1U << 5U,
    rhino_viewport_flags_downgrade = 1U << 6U
} rhino_viewport_flags;

typedef struct rhino_viewport_settings {
    rhino_uuid viewport;
    const rhino_object* _Nullable objects;
    size_t object_count;
    rhino_xform model_pose;
    rhino_xform marked_pose;
    int32_t mark;
    uint32_t level_of_detail;
    double frame_rate;
    int32_t samples;
    rhino_viewport_flags flags;
    uint32_t document;
    bool downgrade;
    uint8_t reserved[3];
} rhino_viewport_settings;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rhino_status rhino_viewport_settings_add(rhino_session* session, const rhino_viewport_settings* settings, rhino_handle* handle);

[[gnu::nothrow]] rhino_status rhino_viewport_frame_rate_read(uint32_t document, rhino_uuid viewport, uint32_t* frames_per_second);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
