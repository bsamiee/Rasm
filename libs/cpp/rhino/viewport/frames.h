#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/buffers.h"
#include "rhino/errors.h"
#include "rhino/geometry.h"
#include "rhino/identities.h"
#include "rhino/pixels.h"
#include "rhino/sdk.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

// --- [READS]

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

typedef struct rhino_frame_plane {
    double x;
    double y;
    double z;
    double w;
} rhino_frame_plane;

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
    const rhino_frame_plane* _Nullable clip_planes;
    size_t clip_plane_count;
} rhino_frame_pass;

typedef enum rhino_frame_mask_kind : uint32_t {
    rhino_frame_mask_kind_wires_alpha,
    rhino_frame_mask_kind_objects_alpha,
    rhino_frame_mask_kind_wires,
    rhino_frame_mask_kind_specular
} rhino_frame_mask_kind;

typedef struct rhino_frame_mask {
    rhino_frame_mask_kind kind;
    int32_t scale;
    rhino_color mask;
    rhino_color background;
    bool ignores_transparency;
    uint8_t reserved[7];
} rhino_frame_mask;

typedef enum rhino_frame_image_kind : uint32_t { rhino_frame_image_kind_depth, rhino_frame_image_kind_selection, rhino_frame_image_kind_mask } rhino_frame_image_kind;

typedef struct rhino_frame_image {
    const rhino_uuid* _Nullable mode;
    rhino_frame_mask mask;
    int32_t width;
    int32_t height;
    rhino_frame_image_kind kind;
    bool inverts_depth;
    uint8_t reserved[3];
} rhino_frame_image;

// --- [DRAWING]

typedef struct rhino_frame_drawer {
    rhino_status (*on)(void* _Nullable context, const rhino_frame* frame, const rhino_frame_pass* pass);
    void* _Nullable context;
} rhino_frame_drawer;

typedef struct rhino_frame_nested {
    const rhino_uuid* _Nullable mode;
    uint32_t channels;
    int32_t level;
    bool active;
    uint8_t reserved[7];
} rhino_frame_nested;

// --- [STARTS]

typedef struct rhino_frame_fill {
    rhino_color top_left;
    rhino_color bottom_left;
    rhino_color top_right;
    rhino_color bottom_right;
    bool set;
    uint8_t reserved[3];
} rhino_frame_fill;

typedef struct rhino_frame_start {
    rhino_uuid viewport;
    rhino_frame_fill* fill;
    uint32_t document;
    bool page_space;
    uint8_t reserved[3];
} rhino_frame_start;

typedef struct rhino_frame_start_callbacks {
    rhino_status (*on)(void* context, const rhino_frame_start* frame);
    void (*released)(void* context);
    void* context;
} rhino_frame_start_callbacks;

// --- [SCOPES]

typedef struct rhino_view_side {
    rhino_uuid viewport;
    rhino_vector2d through;
    rhino_vector2d toward;
} rhino_view_side;

typedef struct rhino_prior_frame rhino_prior_frame;

typedef enum __attribute__((flag_enum)) rhino_frame_push_flags : uint32_t {
    rhino_frame_push_flags_none = 0U,
    rhino_frame_push_flags_clears_depth = 1U << 0U,
    rhino_frame_push_flags_saves_attributes = 1U << 1U,
    rhino_frame_push_flags_saves_back_buffer = 1U << 2U,
    rhino_frame_push_flags_disables_color_write = 1U << 3U,
    rhino_frame_push_flags_clears_depth_in_place = 1U << 4U
} rhino_frame_push_flags;

typedef struct rhino_frame_projection {
    const ON_Viewport* _Nullable projection;
    const ON_Light* _Nonnull const* _Nullable lights;
    size_t light_count;
    const bool* _Nullable clipping;
    const rhino_view_side* _Nullable side;
    rhino_frame_push_flags flags;
    uint32_t reserved;
} rhino_frame_projection;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [READS]

[[gnu::nothrow]] rhino_status rhino_frame_read(CRhinoDisplayPipeline* pipeline, double tolerance, rhino_frame* frame, rhino_frame_pass* _Nullable pass);

[[gnu::nothrow]] rhino_status rhino_frame_image_read(CRhinoDisplayPipeline* pipeline, const rhino_frame_image* image, rhino_rows pixels);

// --- [DRAWING]

[[gnu::nothrow]] rhino_status rhino_frame_draw(CRhinoDisplayPipeline* pipeline, double tolerance, rhino_frame_drawer draw);

[[gnu::nothrow]] rhino_status rhino_frame_draw_nested(CRhinoDisplayPipeline* pipeline, const rhino_frame_nested* nested);

[[gnu::nothrow]] rhino_status rhino_frame_draw_captured(CRhinoDisplayPipeline* pipeline, const ON_Viewport* destination, bool refresh);

// --- [STARTS]

[[gnu::nothrow]] rhino_status rhino_frame_start_add(rhino_session* session, rhino_frame_start_callbacks callbacks, rhino_handle* handle);

// --- [SCOPES]

[[gnu::nothrow]] rhino_status rhino_frame_push(CRhinoDisplayPipeline* pipeline, const rhino_frame_projection* projection, rhino_prior_frame* _Nullable* _Nonnull prior);

[[gnu::nothrow]] rhino_status rhino_frame_pop(CRhinoDisplayPipeline* pipeline, rhino_prior_frame* _Nullable prior);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
