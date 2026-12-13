#pragma once

#ifdef __OBJC__
#import <Metal/MTLBlitCommandEncoder.h>
#import <Metal/MTLDataType.h>
#import <Metal/MTLDevice.h>
#import <Metal/MTLPixelFormat.h>
#import <Metal/MTLTexture.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Pixel_block {
    size_t bytes;
    size_t width;
    size_t height;
} Pixel_block;

typedef struct Pixel_format_layout {
    Pixel_block block;
    MTLDataType component;
    size_t channels;
} Pixel_format_layout;

// --- [OPERATIONS] ----------------------------------------------------------------------

// Pixel_block.bytes of zero marks a format or plane without a linear transfer
[[gnu::nothrow]] Pixel_block pixel_block_layout(MTLPixelFormat format, MTLBlitOption options);
[[gnu::nothrow]] Pixel_format_layout pixel_format_layout(MTLPixelFormat format, MTLBlitOption options);
[[gnu::nothrow]] size_t pixel_transfer_maximum_row_blocks(id<MTLDevice> _Nonnull device, MTLTextureType texture_type, Pixel_block block);

#ifdef __cplusplus
}
#endif
#endif
