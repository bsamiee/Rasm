#pragma once

enum { pixel_maximum_texture_side = 32768 };

#ifdef __OBJC__
#import <Metal/MTLBlitCommandEncoder.h>
#import <Metal/MTLDataType.h>
#import <Metal/MTLDevice.h>
#import <Metal/MTLPixelFormat.h>
#import <Metal/MTLTexture.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct pixel_block {
    size_t bytes;
    size_t width;
    size_t height;
} pixel_block;

typedef struct pixel_layout {
    pixel_block block;
    MTLDataType component;
    MTLDataType sampled;
    size_t channels;
    bool srgb;
} pixel_layout;

typedef enum [[clang::enum_extensibility(closed)]] pixel_plane_packing : uint32_t { pixel_plane_packing_tight, pixel_plane_packing_pitched, pixel_plane_packing_supplied } pixel_plane_packing;

typedef struct pixel_image_stride {
    pixel_plane_packing packing;
    size_t bytes;
} pixel_image_stride;

typedef struct pixel_transfer {
    size_t row_stride;
    size_t image_stride;
    size_t image_bytes;
    size_t required_bytes;
} pixel_transfer;

static_assert(sizeof(pixel_block) == 3U * sizeof(size_t) && alignof(pixel_block) == alignof(size_t));
static_assert(sizeof(pixel_layout) == 7U * sizeof(size_t) && alignof(pixel_layout) == alignof(size_t));

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] pixel_layout pixel_format_layout(MTLPixelFormat format, MTLBlitOption options);
[[gnu::nothrow]] size_t pixel_transfer_row_blocks(pixel_block block, size_t width);
[[gnu::nothrow]] pixel_transfer pixel_transfer_footprint(pixel_block block, MTLSize extent, size_t row_stride, pixel_image_stride image_stride);
[[gnu::nothrow]] size_t pixel_texture_maximum_width(id<MTLDevice> _Nonnull device, MTLTextureType type);
[[gnu::nothrow]] size_t pixel_transfer_maximum_row_blocks(id<MTLDevice> _Nonnull device, MTLTextureType type, pixel_block block);

#ifdef __cplusplus
}
#endif
#endif
