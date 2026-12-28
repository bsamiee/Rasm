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

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
