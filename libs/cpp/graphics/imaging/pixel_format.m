#import "pixel_format.h"

#include <stdint.h>

// --- [OPERATIONS] ----------------------------------------------------------------------

#define TEXEL(Component, Scalar, Channels) ((Pixel_format_layout){.block = {sizeof(Scalar) * (Channels), 1, 1}, .component = MTLDataType##Component, .channels = (Channels)})
#define BLOCK(Bytes, Width, Height) ((Pixel_format_layout){.block = {(Bytes), (Width), (Height)}, .component = MTLDataTypeNone, .channels = 0})
#define ASTC(Width, Height) \
    case MTLPixelFormatASTC_##Width##x##Height##_sRGB: \
    case MTLPixelFormatASTC_##Width##x##Height##_LDR: \
    case MTLPixelFormatASTC_##Width##x##Height##_HDR: \
        return BLOCK(16, Width, Height)

Pixel_format_layout pixel_format_layout(MTLPixelFormat format, MTLBlitOption options) {
    const bool combined = format == MTLPixelFormatDepth32Float_Stencil8;
    const NSUInteger plane = options == MTLBlitOptionNone                                  ? format
                             : combined && options == MTLBlitOptionDepthFromDepthStencil   ? MTLPixelFormatDepth32Float
                             : combined && options == MTLBlitOptionStencilFromDepthStencil ? MTLPixelFormatStencil8
                                                                                           : MTLPixelFormatInvalid;
    switch (plane) {
    case MTLPixelFormatA8Unorm:
    case MTLPixelFormatR8Unorm:
    case MTLPixelFormatR8Unorm_sRGB:
    case MTLPixelFormatR8Uint:
    case MTLPixelFormatStencil8:
        return TEXEL(UChar, uint8_t, 1);
    case MTLPixelFormatR8Snorm:
    case MTLPixelFormatR8Sint:
        return TEXEL(Char, int8_t, 1);
    case MTLPixelFormatR16Unorm:
    case MTLPixelFormatR16Uint:
    case MTLPixelFormatDepth16Unorm:
        return TEXEL(UShort, uint16_t, 1);
    case MTLPixelFormatR16Snorm:
    case MTLPixelFormatR16Sint:
        return TEXEL(Short, int16_t, 1);
    case MTLPixelFormatR16Float:
        return TEXEL(Half, _Float16, 1);
    case MTLPixelFormatRG8Unorm:
    case MTLPixelFormatRG8Unorm_sRGB:
    case MTLPixelFormatRG8Uint:
        return TEXEL(UChar, uint8_t, 2);
    case MTLPixelFormatRG8Snorm:
    case MTLPixelFormatRG8Sint:
        return TEXEL(Char, int8_t, 2);
    case MTLPixelFormatB5G6R5Unorm:
    case MTLPixelFormatA1BGR5Unorm:
    case MTLPixelFormatABGR4Unorm:
    case MTLPixelFormatBGR5A1Unorm:
        return BLOCK(2, 1, 1);
    case MTLPixelFormatRGB8Unorm:
    case MTLPixelFormatRGB8Uint:
        return TEXEL(UChar, uint8_t, 3);
    case MTLPixelFormatRGB8Snorm:
    case MTLPixelFormatRGB8Sint:
        return TEXEL(Char, int8_t, 3);
    case MTLPixelFormatR32Uint:
        return TEXEL(UInt, uint32_t, 1);
    case MTLPixelFormatR32Sint:
        return TEXEL(Int, int32_t, 1);
    case MTLPixelFormatR32Float:
    case MTLPixelFormatDepth32Float:
        return TEXEL(Float, float, 1);
    case MTLPixelFormatRG16Unorm:
    case MTLPixelFormatRG16Uint:
        return TEXEL(UShort, uint16_t, 2);
    case MTLPixelFormatRG16Snorm:
    case MTLPixelFormatRG16Sint:
        return TEXEL(Short, int16_t, 2);
    case MTLPixelFormatRG16Float:
        return TEXEL(Half, _Float16, 2);
    case MTLPixelFormatRGBA8Unorm:
    case MTLPixelFormatRGBA8Unorm_sRGB:
    case MTLPixelFormatRGBA8Uint:
    case MTLPixelFormatBGRA8Unorm:
    case MTLPixelFormatBGRA8Unorm_sRGB:
        return TEXEL(UChar, uint8_t, 4);
    case MTLPixelFormatRGBA8Snorm:
    case MTLPixelFormatRGBA8Sint:
        return TEXEL(Char, int8_t, 4);
    case MTLPixelFormatRGB10A2Unorm:
    case MTLPixelFormatRGB10A2Uint:
    case MTLPixelFormatRG11B10Float:
    case MTLPixelFormatRGB9E5Float:
    case MTLPixelFormatBGR10A2Unorm:
    case MTLPixelFormatBGR10_XR:
    case MTLPixelFormatBGR10_XR_sRGB:
        return BLOCK(4, 1, 1);
    case MTLPixelFormatRGB16Unorm:
    case MTLPixelFormatRGB16Uint:
        return TEXEL(UShort, uint16_t, 3);
    case MTLPixelFormatRGB16Snorm:
    case MTLPixelFormatRGB16Sint:
        return TEXEL(Short, int16_t, 3);
    case MTLPixelFormatRGB16Float:
        return TEXEL(Half, _Float16, 3);
    case MTLPixelFormatRG32Uint:
        return TEXEL(UInt, uint32_t, 2);
    case MTLPixelFormatRG32Sint:
        return TEXEL(Int, int32_t, 2);
    case MTLPixelFormatRG32Float:
        return TEXEL(Float, float, 2);
    case MTLPixelFormatRGBA16Unorm:
    case MTLPixelFormatRGBA16Uint:
        return TEXEL(UShort, uint16_t, 4);
    case MTLPixelFormatRGBA16Snorm:
    case MTLPixelFormatRGBA16Sint:
        return TEXEL(Short, int16_t, 4);
    case MTLPixelFormatRGBA16Float:
        return TEXEL(Half, _Float16, 4);
    case MTLPixelFormatRGB32Uint:
        return TEXEL(UInt, uint32_t, 3);
    case MTLPixelFormatRGB32Sint:
        return TEXEL(Int, int32_t, 3);
    case MTLPixelFormatRGB32Float:
        return TEXEL(Float, float, 3);
    case MTLPixelFormatRGBA32Uint:
        return TEXEL(UInt, uint32_t, 4);
    case MTLPixelFormatRGBA32Sint:
        return TEXEL(Int, int32_t, 4);
    case MTLPixelFormatRGBA32Float:
        return TEXEL(Float, float, 4);
    case MTLPixelFormatBC1_RGBA:
    case MTLPixelFormatBC1_RGBA_sRGB:
    case MTLPixelFormatBC4_RUnorm:
    case MTLPixelFormatBC4_RSnorm:
    case MTLPixelFormatEAC_R11Unorm:
    case MTLPixelFormatEAC_R11Snorm:
    case MTLPixelFormatETC2_RGB8:
    case MTLPixelFormatETC2_RGB8_sRGB:
    case MTLPixelFormatETC2_RGB8A1:
    case MTLPixelFormatETC2_RGB8A1_sRGB:
        return BLOCK(8, 4, 4);
    case MTLPixelFormatBC2_RGBA:
    case MTLPixelFormatBC2_RGBA_sRGB:
    case MTLPixelFormatBC3_RGBA:
    case MTLPixelFormatBC3_RGBA_sRGB:
    case MTLPixelFormatBC5_RGUnorm:
    case MTLPixelFormatBC5_RGSnorm:
    case MTLPixelFormatBC6H_RGBFloat:
    case MTLPixelFormatBC6H_RGBUfloat:
    case MTLPixelFormatBC7_RGBAUnorm:
    case MTLPixelFormatBC7_RGBAUnorm_sRGB:
    case MTLPixelFormatEAC_RG11Unorm:
    case MTLPixelFormatEAC_RG11Snorm:
    case MTLPixelFormatEAC_RGBA8:
    case MTLPixelFormatEAC_RGBA8_sRGB:
        return BLOCK(16, 4, 4);
    case MTLPixelFormatGBGR422:
    case MTLPixelFormatBGRG422:
        return BLOCK(4, 2, 1);
    case MTLPixelFormatBGRA10_XR:
    case MTLPixelFormatBGRA10_XR_sRGB:
        return BLOCK(8, 1, 1);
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
    default:
        return (Pixel_format_layout){0};
    }
}

#undef ASTC
#undef BLOCK
#undef TEXEL

Pixel_block pixel_block_layout(MTLPixelFormat format, MTLBlitOption options) { return pixel_format_layout(format, options).block; }

size_t pixel_transfer_maximum_row_blocks(id<MTLDevice> _Nonnull device, MTLTextureType texture_type, Pixel_block block) {
    const size_t buffer_texture_width = 1ULL << 28U;
    const size_t volume_texture_width = 2048;
    const size_t standard_texture_width = 16384;
    const size_t extended_texture_width = 32768;
    const bool buffer = texture_type == MTLTextureTypeTextureBuffer;
    const size_t unit = buffer ? block.bytes : block.width;
    const size_t width = buffer                                        ? device.maxBufferLength
                         : texture_type == MTLTextureType3D            ? volume_texture_width
                         : [device supportsFamily:MTLGPUFamilyApple10] ? extended_texture_width
                                                                       : standard_texture_width;
    const size_t units = unit == 0 ? 0 : width / unit + (!buffer && width % unit != 0);
    return buffer && units > buffer_texture_width ? buffer_texture_width : units;
}
