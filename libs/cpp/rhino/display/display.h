#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/runtime/runtime.h"

#ifdef __cplusplus
extern "C" {
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum RasmRhinoFrameFlagBits {
    RasmRhinoFrameFlagBitsObjectsShouldDrawWires = 1U << 0U,
    RasmRhinoFrameFlagBitsObjectsShouldDrawShadedMeshes = 1U << 1U,
    RasmRhinoFrameFlagBitsObjectsShouldDrawSilhouetteHighlights = 1U << 2U,
    RasmRhinoFrameFlagBitsInHiddenLinePass = 1U << 3U,
    RasmRhinoFrameFlagBitsSilhouetteAttrIsOn = 1U << 4U,
    RasmRhinoFrameFlagBitsTechPreProcessingObjects = 1U << 5U,
    RasmRhinoFrameFlagBitsTechPreProcessingVisibleMeshes = 1U << 6U,
    RasmRhinoFrameFlagBitsTechDrawingHiddenLines = 1U << 7U,
    RasmRhinoFrameFlagBitsTechDrawingNonTechObjects = 1U << 8U,
    RasmRhinoFrameFlagBitsThickDisplayActive = 1U << 9U,
    RasmRhinoFrameFlagBitsDisplayPrecisionErrorGreater = 1U << 10U,
} RasmRhinoFrameFlagBits;

typedef uint32_t RasmRhinoFrameFlags;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct RasmRhinoBitmap {
    const uint8_t* _Nullable pixels;
    size_t length;
    int32_t width;
    int32_t height;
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

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_display_frame_read(void* _Nonnull pipeline, double tolerance, RasmRhinoFrame* _Nonnull frame);

__attribute__((nothrow)) RasmRhinoStatus
rasm_rhino_display_frame_push(void* _Nonnull pipeline, const void* _Nullable projection, const void* _Nullable lights, uint8_t clears_depth, RasmRhinoPriorFrame* _Nullable* _Nonnull prior);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_display_frame_pop(void* _Nonnull pipeline, RasmRhinoPriorFrame* _Nonnull prior);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_display_image_define(RasmRhinoSession* _Nonnull session,
                                                                         const RasmRhinoBitmap* _Nullable bitmap,
                                                                         const void* _Nullable svg,
                                                                         RasmRhinoHandle* _Nonnull image);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_display_image_draw(RasmRhinoSession* _Nonnull session, void* _Nonnull pipeline, RasmRhinoHandle image, RasmRhinoViewportRectangle destination);

__attribute__((nothrow)) RasmRhinoStatus
rasm_rhino_display_perspective_match(uint32_t view, const RasmRhinoPoint* _Nullable world, const RasmRhinoScreenPoint* _Nullable screen, size_t count, void* _Nonnull viewport);

#ifdef __cplusplus
}
#endif
