#pragma once

#include <stdint.h>

#include "rhino/sdk.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum rhino_focal_blur : uint32_t { rhino_focal_blur_none, rhino_focal_blur_automatic, rhino_focal_blur_manual } rhino_focal_blur;

typedef struct rhino_render_view {
    ON_Viewport* viewport;
    double blur_distance;
    double blur_aperture;
    double blur_jitter;
    uint32_t blur_samples;
    rhino_focal_blur blur;
} rhino_render_view;

typedef enum __attribute__((flag_enum)) rhino_pipeline_stage_flags : uint32_t {
    rhino_pipeline_stage_flags_none = 0U,
    rhino_pipeline_stage_flags_frame_buffer = 1U << 0U,
    rhino_pipeline_stage_flags_bounding_box = 1U << 1U,
    rhino_pipeline_stage_flags_clipping_planes = 1U << 2U,
    rhino_pipeline_stage_flags_frustum = 1U << 3U,
    rhino_pipeline_stage_flags_lighting = 1U << 4U,
    rhino_pipeline_stage_flags_background = 1U << 5U,
    rhino_pipeline_stage_flags_middleground = 1U << 6U,
    rhino_pipeline_stage_flags_foreground = 1U << 7U,
    rhino_pipeline_stage_flags_overlays = 1U << 8U,
    rhino_pipeline_stage_flags_post_process = 1U << 9U,
    rhino_pipeline_stage_flags_show = 1U << 10U
} rhino_pipeline_stage_flags;

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
