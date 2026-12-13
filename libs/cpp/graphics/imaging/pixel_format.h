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

typedef struct pixel_block {
    size_t bytes;
    size_t width;
    size_t height;
} pixel_block;

typedef struct pixel_layout {
    pixel_block block;
    MTLDataType component;
    size_t channels;
} pixel_layout;

// --- [OPERATIONS] ----------------------------------------------------------------------

// pixel_block.bytes of zero marks a format or plane without a linear transfer
[[gnu::nothrow]] pixel_block pixel_block_layout(MTLPixelFormat format, MTLBlitOption options);
[[gnu::nothrow]] pixel_layout pixel_format_layout(MTLPixelFormat format, MTLBlitOption options);
[[gnu::nothrow]] size_t pixel_transfer_maximum_row_blocks(id<MTLDevice> _Nonnull device, MTLTextureType texture_type, pixel_block block);

#ifdef __cplusplus
}
#endif
#endif
