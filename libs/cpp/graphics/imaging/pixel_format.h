#pragma once

#ifdef __OBJC__
#import <Metal/MTLBlitCommandEncoder.h>
#import <Metal/MTLDataType.h>
#import <Metal/MTLDevice.h>
#import <Metal/MTLPixelFormat.h>
#import <Metal/MTLTexture.h>
#include <stddef.h>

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

// A zero byte count denotes a format or plane with no supported linear transfer.
FOUNDATION_EXPORT Pixel_block pixel_block_layout(MTLPixelFormat format, MTLBlitOption options);
FOUNDATION_EXPORT Pixel_format_layout pixel_format_layout(MTLPixelFormat format, MTLBlitOption options);
FOUNDATION_EXPORT size_t pixel_transfer_maximum_row_blocks(id<MTLDevice> _Nonnull device, MTLTextureType texture_type, Pixel_block block)
    NS_SWIFT_NAME(pixelTransferMaximumRowBlocks(_:type:block:));
#endif
