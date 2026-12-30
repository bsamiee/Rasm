#pragma once

#import <Metal/Metal.h>

#include <algorithm>
#include <array>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <optional>
#include <ranges>
#include <span>
#include <type_traits>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/overloaded.hxx"

namespace test::metal {

// --- [TYPES] ---------------------------------------------------------------------------

struct Extent {
    std::uint32_t width;
    std::uint32_t height;

    constexpr auto pixels() const noexcept -> std::size_t { return std::size_t{width} * height; }

    auto texture(id<MTLDevice> _Nullable device,
        MTLPixelFormat format = MTLPixelFormatRGBA16Float,
        MTLStorageMode storage = MTLStorageModeShared,
        bool mipmapped = false,
        std::optional<MTLTextureUsage> usage = {}) const -> id<MTLTexture> _Nullable {
        MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:width height:height mipmapped:mipmapped];
        descriptor.storageMode = storage;
        descriptor.usage = usage.value_or(MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget | (format == MTLPixelFormatDepth32Float ? MTLTextureUsageUnknown : MTLTextureUsageShaderWrite));
        return [device newTextureWithDescriptor:descriptor];
    }
};

// --- [VALUES] --------------------------------------------------------------------------

template <typename Texel>
inline constexpr auto pixel_format = data::outcomes::Overloaded{
    [](std::type_identity<float>) static { return MTLPixelFormatR32Float; },
    [](std::type_identity<std::array<float, 2>>) static { return MTLPixelFormatRG32Float; },
    [](std::type_identity<std::array<float, 4>>) static { return MTLPixelFormatRGBA32Float; },
    [](std::type_identity<_Float16>) static { return MTLPixelFormatR16Float; },
    [](std::type_identity<std::array<_Float16, 2>>) static { return MTLPixelFormatRG16Float; },
    [](std::type_identity<std::array<_Float16, 4>>) static { return MTLPixelFormatRGBA16Float; },
    [](std::type_identity<std::array<std::uint8_t, 4>>) static { return MTLPixelFormatRGBA8Unorm; },
    [](std::type_identity<std::uint32_t>) static { return MTLPixelFormatR32Uint; },
    [](std::type_identity<std::array<std::uint32_t, 2>>) static { return MTLPixelFormatRG32Uint; },
    [](std::type_identity<std::array<std::uint32_t, 4>>) static { return MTLPixelFormatRGBA32Uint; }
}(std::type_identity<Texel>{});

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto surface(id<MTLDevice> _Nonnull device,
    MTLPixelFormat format,
    NSUInteger width,
    NSUInteger height,
    std::optional<NSUInteger> row,
    NSUInteger offset = 0U,
    MTLResourceOptions options = MTLResourceStorageModeShared) -> id<MTLTexture> _Nullable {
    MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:width height:height mipmapped:NO];
    descriptor.resourceOptions = options;
    descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    return row ? [[device newBufferWithLength:offset + *row * height options:options] newTextureWithDescriptor:descriptor offset:offset bytesPerRow:*row]
               : [device newTextureWithDescriptor:descriptor];
}

template <typename Element>
    requires std::is_trivially_copyable_v<Element>
auto buffer_span(id<MTLBuffer> _Nullable buffer [[clang::lifetimebound]]) noexcept -> std::span<Element> {
    const auto contents = buffer != nil && buffer.storageMode == MTLStorageModeShared ? static_cast<Element*>(buffer.contents) : nullptr;
    return data::outcomes::borrowed(contents, buffer.length / sizeof(Element));
}

template <std::unsigned_integral Coordinate, std::invocable<Coordinate, Coordinate> Sample, typename Pixel = std::remove_cvref_t<std::invoke_result_t<Sample&, Coordinate, Coordinate>>>
auto sampled(Coordinate width, Coordinate height, Sample sample) -> std::vector<Pixel> {
    const auto cells = std::views::indices(std::size_t{width} * height);
    std::vector<Pixel> pixels;
    pixels.reserve(cells.size());
    std::ranges::for_each(cells, [&](std::size_t at) { pixels.push_back(std::invoke(sample, static_cast<Coordinate>(at % width), static_cast<Coordinate>(at / width))); });
    return pixels;
}

template <std::unsigned_integral Coordinate>
auto each_texel(const auto& pixels, Coordinate width, auto visit, Coordinate margin = 0U) -> void {
    const auto count = std::ranges::size(pixels);
    const auto edge = std::size_t{margin} * width;
    const auto interior = [=](std::size_t at) {
        const auto x = at % width;
        return std::min(at, count - at - 1U) >= edge && std::min(x, width - x - 1U) >= margin;
    };
    std::ranges::for_each(
        std::views::indices(count) | std::views::filter(interior), [&](std::size_t at) { std::invoke(visit, static_cast<Coordinate>(at % width), static_cast<Coordinate>(at / width), pixels[at]); });
}

inline auto level_region(id<MTLTexture> _Nullable picture, NSUInteger level) -> MTLRegion {
    return MTLRegionMake2D(0U, 0U, std::max<NSUInteger>(picture.width >> level, 1U), std::max<NSUInteger>(picture.height >> level, 1U));
}

template <std::ranges::contiguous_range Samples>
auto write_texels(id<MTLTexture> _Nullable target, const Samples& samples, NSUInteger level = 0U) -> void {
    const auto region = level_region(target, level);
    [target replaceRegion:region mipmapLevel:level withBytes:std::ranges::data(samples) bytesPerRow:region.size.width * sizeof(std::ranges::range_value_t<Samples>)];
}

template <typename Texel = std::array<float, 4>>
auto texels(id<MTLTexture> _Nonnull picture, NSUInteger level = 0U, std::optional<MTLRegion> area = {}) -> std::vector<Texel> {
    const auto region = area.value_or(level_region(picture, level));
    std::vector<Texel> held(region.size.width * region.size.height);
    [picture getBytes:held.data() bytesPerRow:region.size.width * sizeof(Texel) fromRegion:region mipmapLevel:level];
    return held;
}

}
