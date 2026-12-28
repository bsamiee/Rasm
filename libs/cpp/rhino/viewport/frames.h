#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/buffers.h"
#include "rhino/errors.h"
#include "rhino/geometry.h"
#include "rhino/identities.h"
#include "rhino/pixels.h"
#include "rhino/sdk.h"
#include "rhino/views.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

// --- [READS]

typedef struct rhino_frame_plane {
    double x;
    double y;
    double z;
    double w;
} rhino_frame_plane;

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
    rhino_status (*on)(void* _Nullable context, const rhino_frame_start* frame);
    void (*_Nullable released)(void* _Nullable context);
    void* _Nullable context;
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

[[gnu::nothrow]] rhino_status rhino_frame_read(CRhinoDisplayPipeline* pipeline, double tolerance, bool draws, rhino_frame* frame, rhino_frame_pass* _Nullable pass, rhino_rows clip_planes);

[[gnu::nothrow]] rhino_status rhino_frame_image_read(CRhinoDisplayPipeline* pipeline, const rhino_frame_image* image, rhino_rows pixels);

// --- [DRAWING]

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
