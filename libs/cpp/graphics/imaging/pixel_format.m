#import "pixel_format.h"

#include <stdint.h>

// --- [TABLES] --------------------------------------------------------------------------

#define TEXEL(Component, Scalar, Channels, ...) {.block = {sizeof(Scalar) * (Channels), 1, 1}, .component = MTLDataType##Component, .channels = (Channels)__VA_OPT__(, .srgb = __VA_ARGS__)}
#define BLOCK(Bytes, Width, Height, ...) {.block = {(Bytes), (Width), (Height)}, .component = MTLDataTypeNone __VA_OPT__(, .srgb = __VA_ARGS__)}
#define WHOLE(Format, Bits, Unsigned, Signed, Channels) \
    [MTLPixelFormat##Format##Bits##Uint] = TEXEL(Unsigned, uint##Bits##_t, Channels), [MTLPixelFormat##Format##Bits##Sint] = TEXEL(Signed, int##Bits##_t, Channels)
#define NORMAL(Format, Bits, Unsigned, Signed, Channels) \
    WHOLE(Format, Bits, Unsigned, Signed, Channels), [MTLPixelFormat##Format##Bits##Unorm] = TEXEL(Unsigned, uint##Bits##_t, Channels), \
                                                     [MTLPixelFormat##Format##Bits##Snorm] = TEXEL(Signed, int##Bits##_t, Channels)
#define REAL(Format, Bits, Component, Scalar, Channels) [MTLPixelFormat##Format##Bits##Float] = TEXEL(Component, Scalar, Channels)
#define BYTE(Format, Channels) NORMAL(Format, 8, UChar, Char, Channels)
#define SHORT(Format, Channels) NORMAL(Format, 16, UShort, Short, Channels), REAL(Format, 16, Half, _Float16, Channels)
#define WORD(Format, Channels) WHOLE(Format, 32, UInt, Int, Channels), REAL(Format, 32, Float, float, Channels)
#define CHANNELS(Format, Count) BYTE(Format, Count), SHORT(Format, Count), WORD(Format, Count)
#define ENCODED(Format, Bytes) [MTLPixelFormat##Format] = BLOCK(Bytes, 4, 4), [MTLPixelFormat##Format##_sRGB] = BLOCK(Bytes, 4, 4, true)
#define SIGNED(Format, Bytes) [MTLPixelFormat##Format##Unorm] = BLOCK(Bytes, 4, 4), [MTLPixelFormat##Format##Snorm] = BLOCK(Bytes, 4, 4)
#define ASTC(Width, Height) \
    [MTLPixelFormatASTC_##Width##x##Height##_sRGB] = BLOCK(16, Width, Height, true), [MTLPixelFormatASTC_##Width##x##Height##_LDR] = BLOCK(16, Width, Height), \
    [MTLPixelFormatASTC_##Width##x##Height##_HDR] = BLOCK(16, Width, Height)

static const pixel_layout layouts[] = {
    CHANNELS(R, 1),
    CHANNELS(RG, 2),
    CHANNELS(RGB, 3),
    CHANNELS(RGBA, 4),
    [MTLPixelFormatA8Unorm] = TEXEL(UChar, uint8_t, 1),
    [MTLPixelFormatR8Unorm_sRGB] = TEXEL(UChar, uint8_t, 1, true),
    [MTLPixelFormatRG8Unorm_sRGB] = TEXEL(UChar, uint8_t, 2, true),
    [MTLPixelFormatRGBA8Unorm_sRGB] = TEXEL(UChar, uint8_t, 4, true),
    [MTLPixelFormatBGRA8Unorm] = TEXEL(UChar, uint8_t, 4),
    [MTLPixelFormatBGRA8Unorm_sRGB] = TEXEL(UChar, uint8_t, 4, true),
    [MTLPixelFormatStencil8] = TEXEL(UChar, uint8_t, 1),
    [MTLPixelFormatDepth16Unorm] = TEXEL(UShort, uint16_t, 1),
    [MTLPixelFormatDepth32Float] = TEXEL(Float, float, 1),
    [MTLPixelFormatB5G6R5Unorm] = BLOCK(2, 1, 1),
    [MTLPixelFormatA1BGR5Unorm] = BLOCK(2, 1, 1),
    [MTLPixelFormatABGR4Unorm] = BLOCK(2, 1, 1),
    [MTLPixelFormatBGR5A1Unorm] = BLOCK(2, 1, 1),
    [MTLPixelFormatRGB10A2Unorm] = BLOCK(4, 1, 1),
    [MTLPixelFormatRGB10A2Uint] = BLOCK(4, 1, 1),
    [MTLPixelFormatRG11B10Float] = BLOCK(4, 1, 1),
    [MTLPixelFormatRGB9E5Float] = BLOCK(4, 1, 1),
    [MTLPixelFormatBGR10A2Unorm] = BLOCK(4, 1, 1),
    [MTLPixelFormatBGR10_XR] = BLOCK(4, 1, 1),
    [MTLPixelFormatBGR10_XR_sRGB] = BLOCK(4, 1, 1, true),
    [MTLPixelFormatBGRA10_XR] = BLOCK(8, 1, 1),
    [MTLPixelFormatBGRA10_XR_sRGB] = BLOCK(8, 1, 1, true),
    [MTLPixelFormatGBGR422] = BLOCK(4, 2, 1),
    [MTLPixelFormatBGRG422] = BLOCK(4, 2, 1),
    ENCODED(BC1_RGBA, 8),
    ENCODED(BC2_RGBA, 16),
    ENCODED(BC3_RGBA, 16),
    ENCODED(BC7_RGBAUnorm, 16),
    ENCODED(ETC2_RGB8, 8),
    ENCODED(ETC2_RGB8A1, 8),
    ENCODED(EAC_RGBA8, 16),
    SIGNED(BC4_R, 8),
    SIGNED(BC5_RG, 16),
    SIGNED(EAC_R11, 8),
    SIGNED(EAC_RG11, 16),
    [MTLPixelFormatBC6H_RGBFloat] = BLOCK(16, 4, 4),
    [MTLPixelFormatBC6H_RGBUfloat] = BLOCK(16, 4, 4),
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
#undef SIGNED
#undef ENCODED
#undef CHANNELS
#undef WORD
#undef SHORT
#undef BYTE
#undef REAL
#undef NORMAL
#undef WHOLE
#undef BLOCK
#undef TEXEL

// --- [OPERATIONS] ----------------------------------------------------------------------

pixel_layout pixel_format_layout(MTLPixelFormat format, MTLBlitOption options) {
    const bool combined = format == MTLPixelFormatDepth32Float_Stencil8;
    const MTLPixelFormat plane = options == MTLBlitOptionNone                                  ? format
                                 : combined && options == MTLBlitOptionDepthFromDepthStencil   ? MTLPixelFormatDepth32Float
                                 : combined && options == MTLBlitOptionStencilFromDepthStencil ? MTLPixelFormatStencil8
                                                                                               : MTLPixelFormatInvalid;
    constexpr NSUInteger formats = sizeof(layouts) / sizeof(*layouts);
    return layouts[(plane < formats ? plane : MTLPixelFormatInvalid) % formats];
}

size_t pixel_transfer_maximum_row_blocks(id<MTLDevice> _Nonnull device, MTLTextureType texture_type, pixel_block block) {
    const size_t width = texture_type == MTLTextureType3D ? 2048U : [device supportsFamily:MTLGPUFamilyApple10] ? 32768U : 16384U;
    return texture_type == MTLTextureTypeTextureBuffer ? (block.bytes == 0U ? 0U : MIN(device.maxBufferLength / block.bytes, 1UL << 28U)) : (block.width == 0U ? 0U : 1U + (width - 1U) / block.width);
}
