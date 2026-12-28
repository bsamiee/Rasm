#pragma once

#include <stddef.h>
#include <stdint.h>

#include "frames.h"
#include "rhino/values/buffers.h"
#include "rhino/values/errors.h"
#include "rhino/values/geometry.h"
#include "rhino/values/identities.h"
#include "rhino/values/pixels.h"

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

typedef struct rhino_depth_frame {
    rhino_xform pixel_to_world;
    rhino_region area;
    int32_t frame_width;
    int32_t frame_height;
    const float* bottom_up;
    const rhino_pixels* _Nullable color;
} rhino_depth_frame;

typedef struct rhino_depth_snapshot {
    rhino_depth_frame samples;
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

[[gnu::nothrow]] rhino_status rhino_depth_read(void* pipeline, int32_t frame_height, rhino_region region, float* pixels, size_t count, float* _Nullable nearest, float* _Nullable farthest);

[[gnu::nothrow]] rhino_status rhino_depth_client_read(void* viewport, rhino_screen_point client, rhino_depth_hit* hit);

[[gnu::nothrow]] rhino_status rhino_depth_view_sample(uint32_t document, rhino_uuid viewport, const rhino_depth_view* request, rhino_rows snapshots);

[[gnu::nothrow]] rhino_status rhino_depth_seen(void* pipeline, rhino_point place, bool* visible);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
