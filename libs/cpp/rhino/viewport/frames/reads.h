#pragma once

#include <stdint.h>

#include "rhino/values/errors.h"
#include "rhino/values/records.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((flag_enum)) rasm_rhino_frame_flags : uint32_t {
    rasm_rhino_frame_flags_none = 0U,
    rasm_rhino_frame_flags_thick_display_active = 1U << 0U,
    rasm_rhino_frame_flags_display_precision_error_greater = 1U << 1U,
    rasm_rhino_frame_flags_requires_complete_draw = 1U << 2U,
    rasm_rhino_frame_flags_overlay_redraw = 1U << 3U,
    rasm_rhino_frame_flags_auxiliary_pass = 1U << 4U
} rasm_rhino_frame_flags;

typedef enum rasm_rhino_frame_image_kind : uint32_t {
    rasm_rhino_frame_image_kind_depth,
    rasm_rhino_frame_image_kind_selection,
    rasm_rhino_frame_image_kind_wires_alpha,
    rasm_rhino_frame_image_kind_objects_alpha,
    rasm_rhino_frame_image_kind_wires,
    rasm_rhino_frame_image_kind_specular
} rasm_rhino_frame_image_kind;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_frame {
    double thickness_scale;
    const void* _Nullable print_info;
    void* _Nullable device;
    void* _Nullable command_queue;
    void* _Nullable render_encoder;
    uint32_t color_pixel_formats[2];
    uint32_t depth_pixel_format;
    uint32_t stencil_pixel_format;
    uint32_t raster_sample_count;
    uint32_t serial;
    uint32_t stereo_eye;
    rasm_rhino_frame_flags flags;
} rasm_rhino_frame;

typedef struct rasm_rhino_frame_image {
    const void* _Nullable attributes;
    rasm_rhino_frame_image_kind kind;
    int32_t width;
    int32_t height;
    int32_t scale;
    rasm_rhino_color mask;
    rasm_rhino_color background;
    bool inverts_depth;
    bool ignores_transparency;
    uint8_t reserved[6];
} rasm_rhino_frame_image;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_frame_read(void* pipeline, double tolerance, rasm_rhino_frame* frame);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_frame_image_read(void* pipeline, const rasm_rhino_frame_image* image, rasm_rhino_rows pixels);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
