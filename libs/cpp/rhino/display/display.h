#pragma once

#include "rhino/runtime/runtime.h"

#ifdef __cplusplus
extern "C" {
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum RasmRhinoPixelFormat {
    RasmRhinoPixelFormatRGBA32F,
    RasmRhinoPixelFormatRGBA16F,
    RasmRhinoPixelFormatRGBA8,
    RasmRhinoPixelFormatBGRA8,
} RasmRhinoPixelFormat;

typedef enum RasmRhinoRowOrder {
    RasmRhinoRowOrderTopDown,
    RasmRhinoRowOrderBottomUp,
} RasmRhinoRowOrder;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct RasmRhinoMetal {
    void* _Nonnull device;
    void* _Nonnull queue;
} RasmRhinoMetal;

typedef struct RasmRhinoDisplayAttributes {
    RasmRhinoHandle handle;
} RasmRhinoDisplayAttributes;

typedef struct RasmRhinoCacheHandle {
    RasmRhinoHandle handle;
} RasmRhinoCacheHandle;

typedef struct RasmRhinoBitmap {
    const void* _Nullable pixels;
    size_t length;
    int32_t width;
    int32_t height;
    int32_t row_stride;
    RasmRhinoPixelFormat format;
    RasmRhinoRowOrder row_order;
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

// --- [OPERATIONS] ----------------------------------------------------------------------

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_display_metal_read(void* _Nonnull pipeline, RasmRhinoMetal* _Nonnull metal);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_display_attributes_save(RasmRhinoSession* _Nonnull session, void* _Nonnull pipeline, RasmRhinoDisplayAttributes* _Nonnull saved);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_display_attributes_restore(RasmRhinoSession* _Nonnull session, void* _Nonnull pipeline, RasmRhinoDisplayAttributes saved);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_display_cache_handle_add(RasmRhinoSession* _Nonnull session, RasmRhinoCacheHandle* _Nonnull cache);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_display_cache_handle_reset(RasmRhinoSession* _Nonnull session, RasmRhinoCacheHandle cache);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_display_cache_handle_remove(RasmRhinoSession* _Nonnull session, RasmRhinoCacheHandle cache);

__attribute__((nothrow)) RasmRhinoStatus
rasm_rhino_display_bitmap_draw(RasmRhinoSession* _Nonnull session, void* _Nonnull pipeline, RasmRhinoCacheHandle cache, RasmRhinoBitmap bitmap, RasmRhinoViewportRectangle destination);

__attribute__((nothrow)) RasmRhinoStatus
rasm_rhino_display_perspective_match(uint32_t view, const RasmRhinoScreenPoint* _Nullable screen, const RasmRhinoPoint* _Nullable world, size_t count, void* _Nonnull viewport);

#ifdef __cplusplus
}
#endif
