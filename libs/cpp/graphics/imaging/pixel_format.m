#import "pixel_format.h"

#include <stdckdint.h>
#include <stdint.h>

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LAYOUT]

static MTLPixelFormat transfer_format(MTLPixelFormat format, MTLBlitOption options) {
    switch (options) {
    case MTLBlitOptionNone:
        return format;
    case MTLBlitOptionDepthFromDepthStencil:
        return format == MTLPixelFormatDepth32Float_Stencil8 ? MTLPixelFormatDepth32Float : MTLPixelFormatInvalid;
    case MTLBlitOptionStencilFromDepthStencil:
        return format == MTLPixelFormatDepth32Float_Stencil8 ? MTLPixelFormatStencil8 : MTLPixelFormatInvalid;
    case MTLBlitOptionRowLinearPVRTC:
    default:
        return MTLPixelFormatInvalid;
    }
}

#define TEXEL(Component, Scalar, Channels, Sampled, ...) \
    return (pixel_layout) { \
        .block = {sizeof(Scalar) * (Channels), 1, 1}, .component = MTLDataType##Component, .sampled = MTLDataType##Sampled, .channels = (Channels)__VA_OPT__(, .srgb = __VA_ARGS__) \
    }
#define BLOCK(Bytes, Width, Height, Sampled, ...) \
    return (pixel_layout) { .block = {(Bytes), (Width), (Height)}, .component = MTLDataTypeNone, .sampled = MTLDataType##Sampled __VA_OPT__(, .srgb = __VA_ARGS__) }
#define NORMAL(Format, Bits, Unsigned, Signed, Channels) \
    case MTLPixelFormat##Format##Bits##Unorm: \
        TEXEL(Unsigned, uint##Bits##_t, Channels, Float); \
    case MTLPixelFormat##Format##Bits##Uint: \
        TEXEL(Unsigned, uint##Bits##_t, Channels, UInt); \
    case MTLPixelFormat##Format##Bits##Snorm: \
        TEXEL(Signed, int##Bits##_t, Channels, Float); \
    case MTLPixelFormat##Format##Bits##Sint: \
        TEXEL(Signed, int##Bits##_t, Channels, Int)
#define CHANNELS(Format, Count) \
    NORMAL(Format, 8, UChar, Char, Count); \
    NORMAL(Format, 16, UShort, Short, Count); \
    case MTLPixelFormat##Format##16##Float: \
        TEXEL(Half, _Float16, Count, Float); \
    case MTLPixelFormat##Format##32##Uint: \
        TEXEL(UInt, uint32_t, Count, UInt); \
    case MTLPixelFormat##Format##32##Sint: \
        TEXEL(Int, int32_t, Count, Int); \
    case MTLPixelFormat##Format##32##Float: \
        TEXEL(Float, float, Count, Float)
#define ASTC(Width, Height) \
    case MTLPixelFormatASTC_##Width##x##Height##_sRGB: \
        BLOCK(16, Width, Height, Float, true); \
    case MTLPixelFormatASTC_##Width##x##Height##_LDR: \
    case MTLPixelFormatASTC_##Width##x##Height##_HDR: \
        BLOCK(16, Width, Height, Float)

pixel_layout pixel_format_layout(MTLPixelFormat format, MTLBlitOption options) {
    const NSUInteger plane = transfer_format(format, options);
    switch (plane) {
        CHANNELS(R, 1);
        CHANNELS(RG, 2);
        CHANNELS(RGB, 3);
        CHANNELS(RGBA, 4);
    case MTLPixelFormatA8Unorm:
        TEXEL(UChar, uint8_t, 1, Float);
    case MTLPixelFormatStencil8:
        TEXEL(UChar, uint8_t, 1, None);
    case MTLPixelFormatR8Unorm_sRGB:
        TEXEL(UChar, uint8_t, 1, Float, true);
    case MTLPixelFormatRG8Unorm_sRGB:
        TEXEL(UChar, uint8_t, 2, Float, true);
    case MTLPixelFormatRGBA8Unorm_sRGB:
    case MTLPixelFormatBGRA8Unorm_sRGB:
        TEXEL(UChar, uint8_t, 4, Float, true);
    case MTLPixelFormatBGRA8Unorm:
        TEXEL(UChar, uint8_t, 4, Float);
    case MTLPixelFormatDepth16Unorm:
        TEXEL(UShort, uint16_t, 1, None);
    case MTLPixelFormatDepth32Float:
        TEXEL(Float, float, 1, None);
    case MTLPixelFormatB5G6R5Unorm:
    case MTLPixelFormatA1BGR5Unorm:
    case MTLPixelFormatABGR4Unorm:
    case MTLPixelFormatBGR5A1Unorm:
        BLOCK(2, 1, 1, Float);
    case MTLPixelFormatRGB10A2Uint:
        BLOCK(4, 1, 1, UInt);
    case MTLPixelFormatRGB10A2Unorm:
    case MTLPixelFormatRG11B10Float:
    case MTLPixelFormatRGB9E5Float:
    case MTLPixelFormatBGR10A2Unorm:
    case MTLPixelFormatBGR10_XR:
        BLOCK(4, 1, 1, Float);
    case MTLPixelFormatBGR10_XR_sRGB:
        BLOCK(4, 1, 1, Float, true);
    case MTLPixelFormatBGRA10_XR:
        BLOCK(8, 1, 1, Float);
    case MTLPixelFormatBGRA10_XR_sRGB:
        BLOCK(8, 1, 1, Float, true);
    case MTLPixelFormatGBGR422:
    case MTLPixelFormatBGRG422:
        BLOCK(4, 2, 1, Float);
    case MTLPixelFormatBC1_RGBA:
    case MTLPixelFormatBC4_RUnorm:
    case MTLPixelFormatBC4_RSnorm:
    case MTLPixelFormatEAC_R11Unorm:
    case MTLPixelFormatEAC_R11Snorm:
    case MTLPixelFormatETC2_RGB8:
    case MTLPixelFormatETC2_RGB8A1:
        BLOCK(8, 4, 4, Float);
    case MTLPixelFormatBC1_RGBA_sRGB:
    case MTLPixelFormatETC2_RGB8_sRGB:
    case MTLPixelFormatETC2_RGB8A1_sRGB:
        BLOCK(8, 4, 4, Float, true);
    case MTLPixelFormatBC2_RGBA:
    case MTLPixelFormatBC3_RGBA:
    case MTLPixelFormatBC5_RGUnorm:
    case MTLPixelFormatBC5_RGSnorm:
    case MTLPixelFormatBC6H_RGBFloat:
    case MTLPixelFormatBC6H_RGBUfloat:
    case MTLPixelFormatBC7_RGBAUnorm:
    case MTLPixelFormatEAC_RG11Unorm:
    case MTLPixelFormatEAC_RG11Snorm:
    case MTLPixelFormatEAC_RGBA8:
    case MTLPixelFormatASTC_4x4_LDR:
    case MTLPixelFormatASTC_4x4_HDR:
        BLOCK(16, 4, 4, Float);
    case MTLPixelFormatBC2_RGBA_sRGB:
    case MTLPixelFormatBC3_RGBA_sRGB:
    case MTLPixelFormatBC7_RGBAUnorm_sRGB:
    case MTLPixelFormatEAC_RGBA8_sRGB:
    case MTLPixelFormatASTC_4x4_sRGB:
        BLOCK(16, 4, 4, Float, true);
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
    default:
        return (pixel_layout){};
    }
}

#undef ASTC
#undef CHANNELS
#undef NORMAL
#undef BLOCK
#undef TEXEL

// --- [FOOTPRINT]

size_t pixel_transfer_row_blocks(pixel_block block, size_t width) { return width != 0U && block.width != 0U ? 1U + (width - 1U) / block.width : 0U; }

pixel_transfer pixel_transfer_footprint(pixel_block block, MTLSize extent, size_t row_stride, pixel_image_stride image_stride) {
    const size_t columns = pixel_transfer_row_blocks(block, extent.width);
    const bool valid_shape = columns != 0U && block.bytes != 0U && block.height != 0U && extent.height != 0U && extent.depth != 0U;
    const bool supplied = image_stride.packing == pixel_plane_packing_supplied;
    const bool automatic = image_stride.packing == pixel_plane_packing_tight || image_stride.packing == pixel_plane_packing_pitched;
    const bool valid_packing = (supplied && image_stride.bytes != 0U) || (automatic && image_stride.bytes == 0U);
    const bool aligned = valid_shape && valid_packing && row_stride % block.bytes == 0U && image_stride.bytes % block.bytes == 0U;

    size_t row_bytes = 0U;
    const bool row_fits = aligned && (row_stride == 0U || row_stride / block.bytes >= columns) && !ckd_mul(&row_bytes, columns, block.bytes);
    const size_t pitch = row_stride == 0U ? row_bytes : row_stride;
    size_t preceding_rows = 0U;
    size_t image_bytes = 0U;
    const bool image_fits = row_fits && !ckd_mul(&preceding_rows, (extent.height - 1U) / block.height, pitch) && !ckd_add(&image_bytes, preceding_rows, row_bytes);

    size_t stride = supplied ? image_stride.bytes : image_bytes;
    const bool stride_fits = image_fits && (image_stride.packing != pixel_plane_packing_pitched || !ckd_add(&stride, preceding_rows, pitch)) && stride >= image_bytes;
    size_t preceding_images = 0U;
    size_t required = 0U;
    return stride_fits && !ckd_mul(&preceding_images, extent.depth - 1U, stride) && !ckd_add(&required, preceding_images, image_bytes)
               ? (pixel_transfer){.row_stride = pitch, .image_stride = stride, .image_bytes = image_bytes, .required_bytes = required}
               : (pixel_transfer){};
}

// --- [LIMITS]

size_t pixel_texture_maximum_width(id<MTLDevice> _Nonnull device, MTLTextureType type) {
    const bool apple2 = type != MTLTextureType3D && [device supportsFamily:MTLGPUFamilyApple2] && ![device supportsFamily:MTLGPUFamilyApple3];
    return type == MTLTextureType3D                      ? 2048U
           : type == MTLTextureTypeTextureBuffer         ? (size_t)1U << (apple2 ? 26U : 28U)
           : [device supportsFamily:MTLGPUFamilyApple10] ? pixel_maximum_texture_side
           : apple2                                      ? 8192U
                                                         : 16384U;
}

size_t pixel_transfer_maximum_row_blocks(id<MTLDevice> _Nonnull device, MTLTextureType type, pixel_block block) {
    const size_t columns = pixel_transfer_row_blocks(block, pixel_texture_maximum_width(device, type));
    return columns != 0U && block.bytes != 0U ? MIN(columns, device.maxBufferLength / block.bytes) : 0U;
}
