#pragma once

#include "data/parameters/parameter.h"
#include "graphics/shading/primitives.h"

#ifndef __METAL_VERSION__
#include <stddef.h>
#include <stdint.h>
#endif

#ifdef __OBJC__
#import <Metal/MTLBlitCommandEncoder.h>
#import <Metal/MTLDataType.h>
#import <Metal/MTLDevice.h>
#import <Metal/MTLPixelFormat.h>
#import <Metal/MTLTexture.h>
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

CONSTANT int imaging_pixel_maximum_texture_side = 32768;

#ifndef __METAL_VERSION__

#ifdef __OBJC__
#define METAL_ENUM(Name) Name
#else
#define METAL_ENUM(Name) uint64_t
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct imaging_pixel_block {
    size_t bytes;
    size_t width;
    size_t height;
} imaging_pixel_block;

typedef struct imaging_pixel_layout {
    imaging_pixel_block block;
    METAL_ENUM(MTLDataType) component;
    METAL_ENUM(MTLDataType) sampled;
    size_t channels;
    bool srgb;
    bool has_alpha;
    bool supports_atomics;
    bool has_depth;
    bool has_stencil;
} imaging_pixel_layout;

typedef enum __attribute__((enum_extensibility(closed))) imaging_pixel_plane_packing : uint32_t {
    imaging_pixel_plane_packing_tight,
    imaging_pixel_plane_packing_pitched,
    imaging_pixel_plane_packing_supplied
} imaging_pixel_plane_packing;

typedef struct imaging_pixel_image_stride {
    imaging_pixel_plane_packing packing;
    size_t bytes;
} imaging_pixel_image_stride;

typedef struct imaging_pixel_transfer {
    size_t row_stride;
    size_t image_stride;
    size_t image_bytes;
    size_t required_bytes;
} imaging_pixel_transfer;

static_assert(sizeof(imaging_pixel_block) == 3U * sizeof(size_t) && alignof(imaging_pixel_block) == alignof(size_t));
static_assert(sizeof(imaging_pixel_layout) == 7U * sizeof(size_t) && alignof(imaging_pixel_layout) == alignof(size_t));

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEMBER(imaging_pixel_layout, init(format:options:)) imaging_pixel_layout imaging_pixel_format_layout(METAL_ENUM(MTLPixelFormat) format, METAL_ENUM(MTLBlitOption) options);
#undef METAL_ENUM
[[gnu::nothrow]] MEMBER(imaging_pixel_block, rowBlocks(self:width:)) size_t imaging_pixel_transfer_row_blocks(imaging_pixel_block block, size_t width);
#ifdef __OBJC__
[[gnu::nothrow]] size_t imaging_texture_samples(id<MTLTexture> _Nonnull texture);
[[gnu::nothrow]] MEMBER(imaging_pixel_transfer, init(block:extent:rowStride:imageStride:)) imaging_pixel_transfer imaging_pixel_transfer_footprint(
    imaging_pixel_block block, MTLSize extent, size_t row_stride, imaging_pixel_image_stride image_stride);
[[gnu::nothrow]] MEMBER(imaging_pixel_block, maximumTextureWidth(on:type:)) size_t imaging_pixel_texture_maximum_width(id<MTLDevice> _Nonnull device, MTLTextureType type);
[[gnu::nothrow]] MEMBER(imaging_pixel_block, maximumRowBlocks(on:type:self:)) size_t imaging_pixel_transfer_maximum_row_blocks(
    id<MTLDevice> _Nonnull device, MTLTextureType type, imaging_pixel_block block);
#else
[[gnu::nothrow]] size_t imaging_texture_samples(void* _Nonnull texture);
#endif

#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif
