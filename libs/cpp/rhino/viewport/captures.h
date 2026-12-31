#pragma once

#include <stdint.h>

#include "rhino/buffers.h"
#include "rhino/errors.h"
#include "rhino/identities.h"
#include "rhino/pixels.h"
#include "rhino/sdk.h"
#include "rhino/views.h"

#include "frames.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((flag_enum)) rhino_overlay_features_flags : uint32_t {
    rhino_overlay_features_flags_none = 0U,
    rhino_overlay_features_flags_points = 1U << 0U,
    rhino_overlay_features_flags_lights = 1U << 1U,
    rhino_overlay_features_flags_mesh_wires = 1U << 2U,
    rhino_overlay_features_flags_isocurves = 1U << 3U,
    rhino_overlay_features_flags_edges = 1U << 4U,
    rhino_overlay_features_flags_text = 1U << 5U,
    rhino_overlay_features_flags_curves = 1U << 6U,
    rhino_overlay_features_flags_annotations = 1U << 7U,
    rhino_overlay_features_flags_subd_wires = 1U << 8U,
    rhino_overlay_features_flags_section_fill = 1U << 9U,
    rhino_overlay_features_flags_section_boundary = 1U << 10U
} rhino_overlay_features_flags;

typedef enum rhino_view_layer : uint32_t { rhino_view_layer_picture, rhino_view_layer_light, rhino_view_layer_mask, rhino_view_layer_lines, rhino_view_layer_depth } rhino_view_layer;

typedef struct rhino_view_capture {
    rhino_render_view view;
    const DisplayAttrsMgrListDesc* _Nullable description;
    const rhino_pixels* _Nullable lines_over;
    rhino_frame_mask mask;
    rhino_uuid viewport;
    rhino_uuid mode;
    uint32_t document;
    int32_t samples;
    rhino_overlay_features_flags features;
    rhino_view_layer layer;
    float screen_scale;
    bool conduits;
    uint8_t reserved[3];
} rhino_view_capture;

typedef struct rhino_view_image {
    rhino_pixels pixels;
    const float* _Nullable distances;
    double gamma;
    int32_t samples;
    bool post_processed;
    uint8_t reserved[3];
} rhino_view_image;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rhino_status rhino_view_capture_read(const rhino_view_capture* capture, rhino_rows images);

[[gnu::nothrow]] rhino_status rhino_view_render_start(rhino_session* session, const rhino_view_capture* capture, rhino_handle* render);

[[gnu::nothrow]] rhino_status rhino_view_render_read(rhino_session* session, rhino_handle render, rhino_view_layer layer, rhino_rows images);

[[gnu::nothrow]] rhino_status rhino_print_tile_read(const CRhinoPrintInfo* print_info, const rhino_uuid* _Nullable mode, rhino_region tile, rhino_rows pixels);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
