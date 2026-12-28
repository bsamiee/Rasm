#pragma once

#include <stddef.h>
#include <stdint.h>

#include "frames.h"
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

typedef struct rhino_depth_view {
    const rhino_region* _Nullable region;
    int32_t width;
    int32_t height;
    bool color;
    bool crops_color;
    uint8_t reserved[6];
} rhino_depth_view;

typedef struct rhino_depth_snapshot {
    rhino_xform pixel_to_world;
    rhino_region area;
    const float* bottom_up;
    const rhino_pixels* _Nullable color;
    rhino_frame_pass pass;
    uint32_t serial;
    uint32_t document;
} rhino_depth_snapshot;

typedef struct rhino_depth_hit {
    rhino_point world;
    float depth;
    uint32_t reserved;
} rhino_depth_hit;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rhino_status rhino_depth_read(
    CRhinoDisplayPipeline* pipeline, int32_t frame_height, rhino_region region, float* pixels, size_t count, float* _Nullable nearest, float* _Nullable farthest);

[[gnu::nothrow]] rhino_status rhino_depth_client_read(const CRhinoViewport* viewport, rhino_screen_point client, rhino_depth_hit* hit);

[[gnu::nothrow]] rhino_status rhino_depth_view_sample(uint32_t document, rhino_uuid viewport, const rhino_depth_view* request, rhino_rows snapshots);

[[gnu::nothrow]] rhino_status rhino_visible_points_read(CRhinoDisplayPipeline* pipeline, const rhino_point* points, bool* visible, size_t count);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
