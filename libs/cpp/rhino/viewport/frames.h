#pragma once

#include <stdint.h>

#include "rhino/values/buffers.h"
#include "rhino/values/errors.h"
#include "rhino/values/identities.h"
#include "rhino/values/pixels.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((flag_enum)) rhino_frame_flags : uint32_t {
    rhino_frame_flags_none = 0U,
    rhino_frame_flags_thick_display_active = 1U << 0U,
    rhino_frame_flags_display_precision_error_greater = 1U << 1U,
    rhino_frame_flags_requires_complete_draw = 1U << 2U,
    rhino_frame_flags_overlay_redraw = 1U << 3U,
    rhino_frame_flags_auxiliary_pass = 1U << 4U
} rhino_frame_flags;

typedef enum rhino_frame_image_kind : uint32_t {
    rhino_frame_image_kind_depth,
    rhino_frame_image_kind_selection,
    rhino_frame_image_kind_wires_alpha,
    rhino_frame_image_kind_objects_alpha,
    rhino_frame_image_kind_wires,
    rhino_frame_image_kind_specular
} rhino_frame_image_kind;

typedef enum __attribute__((flag_enum)) rhino_frame_push_flags : uint32_t {
    rhino_frame_push_flags_none = 0U,
    rhino_frame_push_flags_clears_depth = 1U << 0U,
    rhino_frame_push_flags_saves_attributes = 1U << 1U,
    rhino_frame_push_flags_saves_back_buffer = 1U << 2U,
    rhino_frame_push_flags_disables_color_write = 1U << 3U,
    rhino_frame_push_flags_clears_depth_in_place = 1U << 4U
} rhino_frame_push_flags;

typedef enum rhino_frame_scope_kind : uint32_t { rhino_frame_scope_kind_projection, rhino_frame_scope_kind_nested, rhino_frame_scope_kind_captured } rhino_frame_scope_kind;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rhino_frame {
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
    uint32_t frames_per_second;
    rhino_frame_flags flags;
    uint32_t reserved;
} rhino_frame;

typedef struct rhino_frame_image {
    const rhino_uuid* _Nullable mode;
    rhino_frame_image_kind kind;
    int32_t width;
    int32_t height;
    int32_t scale;
    rhino_color mask;
    rhino_color background;
    bool inverts_depth;
    bool ignores_transparency;
    uint8_t reserved[6];
} rhino_frame_image;

typedef struct rhino_frame_mask {
    rhino_frame_image_kind kind;
    int32_t scale;
    rhino_color mask;
    rhino_color background;
    bool ignores_transparency;
    uint8_t reserved[7];
} rhino_frame_mask;

typedef struct rhino_frame_projection {
    const void* _Nullable projection;
    const void* _Nullable lights;
    const bool* _Nullable clipping;
    rhino_frame_push_flags flags;
    uint32_t reserved;
} rhino_frame_projection;

typedef struct rhino_frame_nested {
    const rhino_uuid* _Nullable mode;
    uint32_t channels;
    int32_t level;
    bool active;
    uint8_t reserved[7];
} rhino_frame_nested;

typedef union rhino_frame_scope_data {
    rhino_frame_projection projection;
    rhino_frame_nested nested;
    const void* captured;
} rhino_frame_scope_data;

typedef struct rhino_frame_scope {
    rhino_frame_scope_kind kind;
    uint32_t reserved;
    rhino_frame_scope_data data;
} rhino_frame_scope;

// --- [SERVICES] ------------------------------------------------------------------------

typedef struct rhino_prior_frame rhino_prior_frame;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [READS]

[[gnu::nothrow]] rhino_status rhino_frame_read(void* pipeline, double tolerance, rhino_frame* frame);

[[gnu::nothrow]] rhino_status rhino_frame_image_read(void* pipeline, const rhino_frame_image* image, rhino_rows pixels);

// --- [SCOPES]

[[gnu::nothrow]] rhino_status rhino_frame_push(void* pipeline, const rhino_frame_scope* scope, rhino_prior_frame* _Nullable* _Nonnull prior);

[[gnu::nothrow]] rhino_status rhino_frame_pop(void* pipeline, rhino_prior_frame* _Nullable prior);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
