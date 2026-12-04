#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/runtime/runtime.h"

RASM_RHINO_BEGIN

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum RasmRhinoBitmapFormat : uint32_t {
    RasmRhinoBitmapFormatRgba32f,
    RasmRhinoBitmapFormatRgba16f,
    RasmRhinoBitmapFormatRgba8,
    RasmRhinoBitmapFormatBgra8,
} RasmRhinoBitmapFormat;

typedef enum RasmRhinoBitmapFlags : uint32_t {
    RasmRhinoBitmapFlagsNone = 0U,
    RasmRhinoBitmapFlagsBottomUp = 1U << 0U,
} RasmRhinoBitmapFlags;

typedef enum RasmRhinoFrameFlags : uint32_t {
    RasmRhinoFrameFlagsNone = 0U,
    RasmRhinoFrameFlagsThickDisplayActive = 1U << 0U,
    RasmRhinoFrameFlagsDisplayPrecisionErrorGreater = 1U << 1U,
} RasmRhinoFrameFlags;

typedef enum RasmRhinoFramePushFlags : uint32_t {
    RasmRhinoFramePushFlagsNone = 0U,
    RasmRhinoFramePushFlagsClearsDepth = 1U << 0U,
    RasmRhinoFramePushFlagsSavesAttributes = 1U << 1U,
    RasmRhinoFramePushFlagsSavesBackBuffer = 1U << 2U,
    RasmRhinoFramePushFlagsDisablesColorWrite = 1U << 3U,
} RasmRhinoFramePushFlags;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct RasmRhinoBitmap {
    const uint8_t* _Nullable pixels;
    size_t length;
    int32_t width;
    int32_t height;
    RasmRhinoBitmapFormat format;
    RasmRhinoBitmapFlags flags;
} RasmRhinoBitmap;

typedef struct RasmRhinoViewportRectangle {
    int32_t left;
    int32_t top;
    int32_t width;
    int32_t height;
} RasmRhinoViewportRectangle;

typedef struct RasmRhinoScreenPoint {
    int32_t x;
    int32_t y;
} RasmRhinoScreenPoint;

typedef struct RasmRhinoFrame {
    double thickness_scale;
    const void* _Nullable print_info;
    void* _Nullable command_queue;
    void* _Nullable render_encoder;
    uint32_t color_pixel_formats[2];
    uint32_t depth_stencil_pixel_format;
    uint32_t raster_sample_count;
    RasmRhinoFrameFlags flags;
} RasmRhinoFrame;

// --- [SERVICES] ------------------------------------------------------------------------

typedef struct RasmRhinoPriorFrame RasmRhinoPriorFrame;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] RasmRhinoStatus rasm_rhino_display_frame_read(void* pipeline, double tolerance, RasmRhinoFrame* frame);

[[gnu::nothrow]] RasmRhinoStatus
rasm_rhino_display_frame_push(void* pipeline, const void* _Nullable projection, const void* _Nullable lights, RasmRhinoFramePushFlags flags, RasmRhinoPriorFrame* _Nullable* _Nonnull prior);

[[gnu::nothrow]] RasmRhinoStatus rasm_rhino_display_frame_pop(void* pipeline, RasmRhinoPriorFrame* prior);

[[gnu::nothrow]] RasmRhinoStatus rasm_rhino_display_depth_read(void* pipeline, RasmRhinoViewportRectangle region, float* pixels, size_t count, float* _Nullable min_depth, float* _Nullable max_depth);

[[gnu::nothrow]] RasmRhinoStatus rasm_rhino_display_bitmap_image_define(RasmRhinoSession* session, RasmRhinoBitmap bitmap, RasmRhinoHandle* image);

[[gnu::nothrow]] RasmRhinoStatus rasm_rhino_display_svg_image_define(RasmRhinoSession* session, const void* svg, RasmRhinoHandle* image);

[[gnu::nothrow]] RasmRhinoStatus rasm_rhino_display_image_draw(RasmRhinoSession* session, void* pipeline, RasmRhinoHandle image, RasmRhinoViewportRectangle destination);

[[gnu::nothrow]] RasmRhinoStatus rasm_rhino_display_perspective_match(uint32_t view, const RasmRhinoPoint* _Nullable world, const RasmRhinoScreenPoint* _Nullable screen, size_t count, void* viewport);

RASM_RHINO_END
