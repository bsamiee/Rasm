#pragma once

#include <stdint.h>

#include "rhino/geometry.h"
#include "rhino/identities.h"
#include "rhino/pixels.h"
#include "rhino/sdk.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

// --- [CAMERAS]

typedef enum rhino_focal_blur : uint32_t { rhino_focal_blur_none, rhino_focal_blur_automatic, rhino_focal_blur_manual } rhino_focal_blur;

typedef struct rhino_render_view {
    ON_Viewport* _Nullable viewport;
    double blur_distance;
    double blur_aperture;
    double blur_jitter;
    uint32_t blur_samples;
    rhino_focal_blur blur;
} rhino_render_view;

// --- [FRAMES]

typedef enum __attribute__((flag_enum)) rhino_frame_flags : uint32_t {
    rhino_frame_flags_none = 0U,
    rhino_frame_flags_thick_display_active = 1U << 0U,
    rhino_frame_flags_display_precision_error_greater = 1U << 1U,
    rhino_frame_flags_requires_complete_draw = 1U << 2U,
    rhino_frame_flags_overlay_redraw = 1U << 3U,
    rhino_frame_flags_auxiliary_pass = 1U << 4U,
    rhino_frame_flags_printing = 1U << 5U,
    rhino_frame_flags_view_capture = 1U << 6U
} rhino_frame_flags;

typedef struct rhino_frame {
    double thickness_scale;
    double pixel_scale;
    double paper_scale;
    double width_scale;
    const CRhinoPrintInfo* _Nullable print_info;
    void* _Nullable device;
    void* _Nullable command_queue;
    void* _Nullable render_encoder;
    uint32_t color_pixel_formats[2];
    uint32_t depth_pixel_format;
    uint32_t stencil_pixel_format;
    uint32_t raster_sample_count;
    uint32_t serial;
    uint32_t stereo_eye;
    uint32_t frames_per_second;
    rhino_frame_flags flags;
    uint32_t reserved;
} rhino_frame;

typedef struct rhino_frame_screen_port {
    int32_t left;
    int32_t right;
    int32_t bottom;
    int32_t top;
    int32_t near_depth;
    int32_t far_depth;
} rhino_frame_screen_port;

typedef enum rhino_frame_attachment_source : uint32_t { rhino_frame_attachment_source_unavailable, rhino_frame_attachment_source_inferred } rhino_frame_attachment_source;

typedef struct rhino_frame_pass {
    rhino_uuid viewport;
    int32_t frame_width;
    int32_t frame_height;
    uint32_t channel;
    int32_t render_pass;
    int32_t nest_level;
    rhino_frame_attachment_source attachments;
    rhino_region viewport_port;
    rhino_xform world_to_clip;
    rhino_frame_screen_port screen_port;
    rhino_screen_point framebuffer_origin;
    int32_t framebuffer_width;
    int32_t framebuffer_height;
    double dpi_scale;
} rhino_frame_pass;

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
