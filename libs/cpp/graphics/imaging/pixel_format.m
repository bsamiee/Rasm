#import "pixel_format.h"

#include <stdckdint.h>
#include <stdint.h>

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LAYOUT]

#define TEXEL(Format, Component, Scalar, Count, Sampled, ...) \
    [MTLPixelFormat##Format] = {.block = {sizeof(Scalar) * (Count), 1, 1}, .component = MTLDataType##Component, .sampled = MTLDataType##Sampled, .channels = (Count)__VA_OPT__(, .srgb = __VA_ARGS__)}
#define BLOCK(Format, Bytes, Width, Height, Sampled, ...) [MTLPixelFormat##Format] = {.block = {Bytes, Width, Height}, .sampled = MTLDataType##Sampled __VA_OPT__(, .srgb = __VA_ARGS__)}
#define NORMAL(Format, Bits, Unsigned, Signed, Count) \
    TEXEL(Format##Bits##Unorm, Unsigned, uint##Bits##_t, Count, Float), TEXEL(Format##Bits##Uint, Unsigned, uint##Bits##_t, Count, UInt), \
        TEXEL(Format##Bits##Snorm, Signed, int##Bits##_t, Count, Float), TEXEL(Format##Bits##Sint, Signed, int##Bits##_t, Count, Int)
#define CHANNELS(Format, Count) \
    NORMAL(Format, 8, UChar, Char, Count), NORMAL(Format, 16, UShort, Short, Count), TEXEL(Format##16##Float, Half, _Float16, Count, Float), TEXEL(Format##32##Uint, UInt, uint32_t, Count, UInt), \
        TEXEL(Format##32##Sint, Int, int32_t, Count, Int), TEXEL(Format##32##Float, Float, float, Count, Float)
#define BLOCKS(Format, Bytes, Side) BLOCK(Format, Bytes, Side, Side, Float), BLOCK(Format##_sRGB, Bytes, Side, Side, Float, true)
#define ASTC(Width, Height) \
    BLOCK(ASTC_##Width##x##Height##_sRGB, 16, Width, Height, Float, true), BLOCK(ASTC_##Width##x##Height##_LDR, 16, Width, Height, Float), \
        BLOCK(ASTC_##Width##x##Height##_HDR, 16, Width, Height, Float)

static const imaging_pixel_layout layouts[] = {
    CHANNELS(R, 1),
    CHANNELS(RG, 2),
    CHANNELS(RGB, 3),
    CHANNELS(RGBA, 4),
    TEXEL(A8Unorm, UChar, uint8_t, 1, Float),
    TEXEL(Stencil8, UChar, uint8_t, 1, None),
    TEXEL(R8Unorm_sRGB, UChar, uint8_t, 1, Float, true),
    TEXEL(RG8Unorm_sRGB, UChar, uint8_t, 2, Float, true),
    TEXEL(RGBA8Unorm_sRGB, UChar, uint8_t, 4, Float, true),
    TEXEL(BGRA8Unorm_sRGB, UChar, uint8_t, 4, Float, true),
    TEXEL(BGRA8Unorm, UChar, uint8_t, 4, Float),
    TEXEL(Depth16Unorm, UShort, uint16_t, 1, None),
    TEXEL(Depth32Float, Float, float, 1, None),
    BLOCK(B5G6R5Unorm, 2, 1, 1, Float),
    BLOCK(A1BGR5Unorm, 2, 1, 1, Float),
    BLOCK(ABGR4Unorm, 2, 1, 1, Float),
    BLOCK(BGR5A1Unorm, 2, 1, 1, Float),
    BLOCK(RGB10A2Uint, 4, 1, 1, UInt),
    BLOCK(RGB10A2Unorm, 4, 1, 1, Float),
    BLOCK(RG11B10Float, 4, 1, 1, Float),
    BLOCK(RGB9E5Float, 4, 1, 1, Float),
    BLOCK(BGR10A2Unorm, 4, 1, 1, Float),
    BLOCK(GBGR422, 4, 2, 1, Float),
    BLOCK(BGRG422, 4, 2, 1, Float),
    BLOCK(BC4_RUnorm, 8, 4, 4, Float),
    BLOCK(BC4_RSnorm, 8, 4, 4, Float),
    BLOCK(EAC_R11Unorm, 8, 4, 4, Float),
    BLOCK(EAC_R11Snorm, 8, 4, 4, Float),
    BLOCK(BC5_RGUnorm, 16, 4, 4, Float),
    BLOCK(BC5_RGSnorm, 16, 4, 4, Float),
    BLOCK(BC6H_RGBFloat, 16, 4, 4, Float),
    BLOCK(BC6H_RGBUfloat, 16, 4, 4, Float),
    BLOCK(EAC_RG11Unorm, 16, 4, 4, Float),
    BLOCK(EAC_RG11Snorm, 16, 4, 4, Float),
    BLOCKS(BGR10_XR, 4, 1),
    BLOCKS(BGRA10_XR, 8, 1),
    BLOCKS(BC1_RGBA, 8, 4),
    BLOCKS(ETC2_RGB8, 8, 4),
    BLOCKS(ETC2_RGB8A1, 8, 4),
    BLOCKS(BC2_RGBA, 16, 4),
    BLOCKS(BC3_RGBA, 16, 4),
    BLOCKS(BC7_RGBAUnorm, 16, 4),
    BLOCKS(EAC_RGBA8, 16, 4),
    ASTC(4, 4),
    ASTC(5, 4),
    ASTC(5, 5),
    ASTC(6, 5),
    ASTC(6, 6),
    ASTC(8, 5),
    ASTC(8, 6),
    ASTC(8, 8),
    ASTC(10, 5),
    ASTC(10, 6),
    ASTC(10, 8),
    ASTC(10, 10),
    ASTC(12, 10),
    ASTC(12, 12)
};

#undef ASTC
#undef BLOCKS
#undef CHANNELS
#undef NORMAL
#undef BLOCK
#undef TEXEL

imaging_pixel_layout imaging_pixel_format_layout(MTLPixelFormat format, MTLBlitOption options) {
    enum { count = sizeof(layouts) / sizeof(*layouts) };

    const bool parted = format == MTLPixelFormatDepth32Float_Stencil8;
    const NSUInteger plane = options == MTLBlitOptionNone                                ? format
                             : parted && options == MTLBlitOptionDepthFromDepthStencil   ? MTLPixelFormatDepth32Float
                             : parted && options == MTLBlitOptionStencilFromDepthStencil ? MTLPixelFormatStencil8
                                                                                         : MTLPixelFormatInvalid;
    return plane < count ? layouts[plane % count] : (imaging_pixel_layout){};
}

// --- [FOOTPRINT]

size_t imaging_pixel_transfer_row_blocks(imaging_pixel_block block, size_t width) { return width != 0U && block.width != 0U ? 1U + (width - 1U) / block.width : 0U; }

imaging_pixel_transfer imaging_pixel_transfer_footprint(imaging_pixel_block block, MTLSize extent, size_t row_stride, imaging_pixel_image_stride image_stride) {
    const size_t columns = imaging_pixel_transfer_row_blocks(block, extent.width);
    const bool valid_shape = columns != 0U && block.bytes != 0U && block.height != 0U && extent.height != 0U && extent.depth != 0U;
    const bool supplied = image_stride.packing == imaging_pixel_plane_packing_supplied;
    const bool aligned = valid_shape && row_stride % block.bytes == 0U && (supplied ? image_stride.bytes != 0U && image_stride.bytes % block.bytes == 0U : image_stride.bytes == 0U);

    size_t row_bytes = 0U;
    const bool row_fits = aligned && !ckd_mul(&row_bytes, columns, block.bytes) && (row_stride == 0U || row_stride >= row_bytes);
    const size_t pitch = row_stride == 0U ? row_bytes : row_stride;
    size_t preceding_rows = 0U;
    size_t image_bytes = 0U;
    const bool image_fits = row_fits && !ckd_mul(&preceding_rows, (extent.height - 1U) / block.height, pitch) && !ckd_add(&image_bytes, preceding_rows, row_bytes);

    size_t stride = supplied ? image_stride.bytes : image_bytes;
    const bool stride_fits = image_fits && (image_stride.packing != imaging_pixel_plane_packing_pitched || !ckd_add(&stride, preceding_rows, pitch)) && stride >= image_bytes;
    size_t preceding_images = 0U;
    size_t required = 0U;
    return stride_fits && !ckd_mul(&preceding_images, extent.depth - 1U, stride) && !ckd_add(&required, preceding_images, image_bytes)
               ? (imaging_pixel_transfer){.row_stride = pitch, .image_stride = stride, .image_bytes = image_bytes, .required_bytes = required}
               : (imaging_pixel_transfer){};
}

// --- [LIMITS]

size_t imaging_pixel_texture_maximum_width(id<MTLDevice> _Nonnull device, MTLTextureType type) {
    const bool apple2 = type != MTLTextureType3D && [device supportsFamily:MTLGPUFamilyApple2] && ![device supportsFamily:MTLGPUFamilyApple3];
    return type == MTLTextureType3D                      ? 2048U
           : type == MTLTextureTypeTextureBuffer         ? (size_t)1U << (apple2 ? 26U : 28U)
           : [device supportsFamily:MTLGPUFamilyApple10] ? imaging_pixel_maximum_texture_side
           : apple2                                      ? 8192U
                                                         : 16384U;
}

size_t imaging_pixel_transfer_maximum_row_blocks(id<MTLDevice> _Nonnull device, MTLTextureType type, imaging_pixel_block block) {
    const size_t columns = imaging_pixel_transfer_row_blocks(block, imaging_pixel_texture_maximum_width(device, type));
    return columns != 0U && block.bytes != 0U ? MIN(columns, device.maxBufferLength / block.bytes) : 0U;
}
