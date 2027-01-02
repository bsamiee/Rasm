#include "pixel_format.h"

#include <stdckdint.h>
#include <stdint.h>

#include "kernel.h"

// --- [VALUES] --------------------------------------------------------------------------

#define TEXEL(Format, Component, Scalar, Count, Sampled, ...) \
    case MTLPixelFormat##Format: \
        return (imaging_pixel_layout) { \
            .block = {sizeof(Scalar) * (Count), 1, 1}, .component = MTLDataType##Component, .sampled = MTLDataType##Sampled, .channels = (Count), \
            .has_alpha = (Count) == 4 || MTLPixelFormat##Format == MTLPixelFormatA8Unorm, \
            .supports_atomics = \
                MTLPixelFormat##Format == MTLPixelFormatR32Uint || MTLPixelFormat##Format == MTLPixelFormatR32Sint || MTLPixelFormat##Format == MTLPixelFormatRG32Uint __VA_OPT__(, __VA_ARGS__) \
        }
#define NORMAL(Format, Bits, Unsigned, Signed, Count) \
    TEXEL(Format##Bits##Unorm, Unsigned, uint##Bits##_t, Count, Float); \
    TEXEL(Format##Bits##Uint, Unsigned, uint##Bits##_t, Count, UInt); \
    TEXEL(Format##Bits##Snorm, Signed, int##Bits##_t, Count, Float); \
    TEXEL(Format##Bits##Sint, Signed, int##Bits##_t, Count, Int)
#define CHANNELS(Format, Count) \
    NORMAL(Format, 8, UChar, Char, Count); \
    NORMAL(Format, 16, UShort, Short, Count); \
    TEXEL(Format##16##Float, Half, _Float16, Count, Float); \
    TEXEL(Format##32##Uint, UInt, uint32_t, Count, UInt); \
    TEXEL(Format##32##Sint, Int, int32_t, Count, Int); \
    TEXEL(Format##32##Float, Float, float, Count, Float)
#define BLOCK(Bytes, Width, Height, Sampled, ...) \
    (imaging_pixel_layout) { .block = {(Bytes), (Width), (Height)}, .sampled = MTLDataType##Sampled __VA_OPT__(, __VA_ARGS__) }
#define BLOCKS(Format, Bytes, Side, Alpha) \
    case MTLPixelFormat##Format: \
        return BLOCK(Bytes, Side, Side, Float, .has_alpha = (Alpha)); \
    case MTLPixelFormat##Format##_sRGB: \
        return BLOCK(Bytes, Side, Side, Float, .srgb = true, .has_alpha = (Alpha))
#define ASTC(Width, Height) \
    case MTLPixelFormatASTC_##Width##x##Height##_sRGB: \
        return BLOCK(16, Width, Height, Float, .srgb = true, .has_alpha = true); \
    case MTLPixelFormatASTC_##Width##x##Height##_LDR: \
    case MTLPixelFormatASTC_##Width##x##Height##_HDR: \
        return BLOCK(16, Width, Height, Float, .has_alpha = true)

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LAYOUT]

imaging_pixel_layout imaging_pixel_format_layout(MTLPixelFormat format, MTLBlitOption options) {
    const bool parted = format == MTLPixelFormatDepth32Float_Stencil8;
    const NSUInteger plane = options == MTLBlitOptionNone                                ? format
                             : parted && options == MTLBlitOptionDepthFromDepthStencil   ? MTLPixelFormatDepth32Float
                             : parted && options == MTLBlitOptionStencilFromDepthStencil ? MTLPixelFormatStencil8
                                                                                         : MTLPixelFormatInvalid;
    switch (plane) {
        CHANNELS(R, 1);
        CHANNELS(RG, 2);
        CHANNELS(RGB, 3);
        CHANNELS(RGBA, 4);
        TEXEL(A8Unorm, UChar, uint8_t, 1, Float);
        TEXEL(Stencil8, UChar, uint8_t, 1, None, .has_stencil = true);
        TEXEL(R8Unorm_sRGB, UChar, uint8_t, 1, Float, .srgb = true);
        TEXEL(RG8Unorm_sRGB, UChar, uint8_t, 2, Float, .srgb = true);
        TEXEL(RGBA8Unorm_sRGB, UChar, uint8_t, 4, Float, .srgb = true);
        TEXEL(BGRA8Unorm_sRGB, UChar, uint8_t, 4, Float, .srgb = true);
        TEXEL(BGRA8Unorm, UChar, uint8_t, 4, Float);
        TEXEL(Depth16Unorm, UShort, uint16_t, 1, None, .has_depth = true);
        TEXEL(Depth32Float, Float, float, 1, None, .has_depth = true);
        BLOCKS(BGR10_XR, 4, 1, false);
        BLOCKS(BGRA10_XR, 8, 1, true);
        BLOCKS(BC1_RGBA, 8, 4, true);
        BLOCKS(ETC2_RGB8, 8, 4, false);
        BLOCKS(ETC2_RGB8A1, 8, 4, true);
        BLOCKS(BC2_RGBA, 16, 4, true);
        BLOCKS(BC3_RGBA, 16, 4, true);
        BLOCKS(BC7_RGBAUnorm, 16, 4, true);
        BLOCKS(EAC_RGBA8, 16, 4, true);
        ASTC(4, 4);
        ASTC(5, 4);
        ASTC(5, 5);
        ASTC(6, 5);
        ASTC(6, 6);
        ASTC(8, 5);
        ASTC(8, 6);
        ASTC(8, 8);
        ASTC(10, 5);
        ASTC(10, 6);
        ASTC(10, 8);
        ASTC(10, 10);
        ASTC(12, 10);
        ASTC(12, 12);
    case MTLPixelFormatDepth32Float_Stencil8:
        return (imaging_pixel_layout){.has_depth = true, .has_stencil = true};
    case MTLPixelFormatX32_Stencil8:
        return (imaging_pixel_layout){.has_stencil = true};
    case MTLPixelFormatB5G6R5Unorm:
        return BLOCK(2, 1, 1, Float);
    case MTLPixelFormatA1BGR5Unorm:
    case MTLPixelFormatABGR4Unorm:
    case MTLPixelFormatBGR5A1Unorm:
        return BLOCK(2, 1, 1, Float, .has_alpha = true);
    case MTLPixelFormatRGB10A2Uint:
        return BLOCK(4, 1, 1, UInt, .has_alpha = true);
    case MTLPixelFormatRGB10A2Unorm:
    case MTLPixelFormatBGR10A2Unorm:
        return BLOCK(4, 1, 1, Float, .has_alpha = true);
    case MTLPixelFormatRG11B10Float:
    case MTLPixelFormatRGB9E5Float:
        return BLOCK(4, 1, 1, Float);
    case MTLPixelFormatGBGR422:
    case MTLPixelFormatBGRG422:
        return BLOCK(4, 2, 1, Float);
    case MTLPixelFormatBC4_RUnorm:
    case MTLPixelFormatBC4_RSnorm:
    case MTLPixelFormatEAC_R11Unorm:
    case MTLPixelFormatEAC_R11Snorm:
        return BLOCK(8, 4, 4, Float);
    case MTLPixelFormatBC5_RGUnorm:
    case MTLPixelFormatBC5_RGSnorm:
    case MTLPixelFormatEAC_RG11Unorm:
    case MTLPixelFormatEAC_RG11Snorm:
    case MTLPixelFormatBC6H_RGBFloat:
    case MTLPixelFormatBC6H_RGBUfloat:
        return BLOCK(16, 4, 4, Float);
    default:
        return (imaging_pixel_layout){};
    }
}

#undef ASTC
#undef BLOCKS
#undef CHANNELS
#undef NORMAL
#undef BLOCK
#undef TEXEL

size_t imaging_texture_samples(id<MTLTexture> _Nonnull texture) { return texture.sampleCount; }

// --- [FOOTPRINT]

size_t imaging_pixel_transfer_row_blocks(imaging_pixel_block block, size_t width) { return width != 0U && block.width != 0U ? 1U + (width - 1U) / block.width : 0U; }

imaging_pixel_transfer imaging_pixel_transfer_footprint(imaging_pixel_block block, MTLSize extent, size_t row_stride, imaging_pixel_image_stride image_stride) {
    const size_t columns = imaging_pixel_transfer_row_blocks(block, extent.width);
    const bool supplied = image_stride.packing == imaging_pixel_plane_packing_supplied;
    const bool aligned = block.bytes != 0U && row_stride % block.bytes == 0U && (supplied ? image_stride.bytes != 0U && image_stride.bytes % block.bytes == 0U : image_stride.bytes == 0U);
    size_t row_bytes = 0U;
    const bool row_fits = aligned && columns != 0U && !ckd_mul(&row_bytes, columns, block.bytes);
    imaging_pixel_transfer transfer = {.row_stride = row_stride == 0U ? row_bytes : row_stride};
    size_t preceding = 0U;
    const bool image_fits = row_fits && transfer.row_stride >= row_bytes && block.height != 0U && extent.height != 0U && !ckd_mul(&preceding, (extent.height - 1U) / block.height, transfer.row_stride)
                            && !ckd_add(&transfer.image_bytes, preceding, row_bytes);
    transfer.image_stride = supplied ? image_stride.bytes : transfer.image_bytes;
    return image_fits && (image_stride.packing != imaging_pixel_plane_packing_pitched || !ckd_add(&transfer.image_stride, preceding, transfer.row_stride))
                   && transfer.image_stride >= transfer.image_bytes && extent.depth != 0U && !ckd_mul(&preceding, extent.depth - 1U, transfer.image_stride)
                   && !ckd_add(&transfer.required_bytes, preceding, transfer.image_bytes)
               ? transfer
               : (imaging_pixel_transfer){};
}

// --- [LIMITS]

size_t imaging_pixel_texture_maximum_width(id<MTLDevice> _Nonnull device, MTLTextureType type) {
    switch (type) {
    case MTLTextureType1D:
    case MTLTextureType1DArray:
    case MTLTextureType2D:
    case MTLTextureType2DArray:
    case MTLTextureType2DMultisample:
    case MTLTextureType2DMultisampleArray:
    case MTLTextureTypeCube:
    case MTLTextureTypeCubeArray:
        return [device supportsFamily:MTLGPUFamilyApple10] ? shading_grid_longest_side : shading_grid_common_side;
    case MTLTextureType3D:
        return 2048U;
    case MTLTextureTypeTextureBuffer:
        return 1U << 28U;
    }
    return 0U;
}

size_t imaging_pixel_transfer_maximum_row_blocks(id<MTLDevice> _Nonnull device, MTLTextureType type, imaging_pixel_block block) {
    const size_t columns = imaging_pixel_transfer_row_blocks(block, imaging_pixel_texture_maximum_width(device, type));
    return columns != 0U && block.bytes != 0U ? MIN(columns, device.maxBufferLength / block.bytes) : 0U;
}
