#pragma once

#import <Metal/Metal.h>
#include <catch2/catch_test_macros.hpp>

#include <algorithm>
#include <concepts>
#include <cstdint>
#include <functional>
#include <ranges>
#include <vector>

#include "metal/operation.hpp"

namespace imaging {

// --- [FIXTURES] ------------------------------------------------------------------------

struct Relief_stage : test::metal::Operation_stage {
    using Operation_stage::Operation_stage;

    auto target(MTLPixelFormat format, bool mipmapped = false) const -> id<MTLTexture> _Nonnull {
        MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:size.width height:size.height mipmapped:mipmapped];
        descriptor.storageMode = MTLStorageModeShared;
        descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        const id<MTLTexture> made = [device newTextureWithDescriptor:descriptor];
        REQUIRE(made != nil);
        return made;
    }

    auto numbered(std::regular_invocable<std::uint32_t, std::uint32_t> auto number) const -> id<MTLTexture> _Nonnull {
        const auto named = [&](std::uint32_t at) -> std::uint32_t { return std::invoke(number, at % size.width, at / size.width); };
        const auto numbers = std::views::indices(size.width * size.height) | std::views::transform(named) | std::ranges::to<std::vector>();
        const auto made = target(MTLPixelFormatR32Uint);
        [made replaceRegion:MTLRegionMake2D(0U, 0U, size.width, size.height) mipmapLevel:0U withBytes:numbers.data() bytesPerRow:size.width * sizeof(numbers.front())];
        return made;
    }

    template <typename Texel>
    auto texels(id<MTLTexture> _Nonnull picture, NSUInteger level = 0U) const -> std::vector<Texel> {
        const auto region = MTLRegionMake2D(0U, 0U, std::max<NSUInteger>(picture.width >> level, 1U), std::max<NSUInteger>(picture.height >> level, 1U));
        std::vector<Texel> held(region.size.width * region.size.height);
        [picture getBytes:held.data() bytesPerRow:region.size.width * sizeof(Texel) fromRegion:region mipmapLevel:level];
        return held;
    }
};

}
