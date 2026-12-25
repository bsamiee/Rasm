#pragma once

#import <Metal/MTLPixelFormat.h>
#import <Metal/MTLTexture.h>
#include <Metal/MTLTypes.h>
#include <objc/objc.h>

#include <cstddef>
#include <string>
#include <utility>
#include <vector>

#include "metal/compute.hpp"
#include "metal/image.hpp"

extern "C" {
#include "graphics/imaging/relief/domain.h"
}

namespace imaging {

// --- [FIXTURES] ------------------------------------------------------------------------

struct Relief_passes {
    std::reference_wrapper<const Image> image;

    auto target(MTLPixelFormat format = MTLPixelFormatRGBA32Float) const -> id<MTLTexture> { return target(image.get().extent, format); }

    auto target(MTLSize extent, MTLPixelFormat format = MTLPixelFormatRGBA32Float) const -> id<MTLTexture> {
        return checked(image.get().gpu.texture(extent, format, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite));
    }

    auto storage(std::size_t bytes) const -> id<MTLBuffer> { return checked(image.get().gpu.buffer(bytes)); }
};

inline auto step(std::string entry, MTLSize grid, std::vector<test::metal::Texture_binding> textures, std::vector<test::metal::Buffer_binding> buffers = {}) -> Step {
    return test::metal::Dispatch{.entry = std::move(entry), .grid = grid, .buffers = std::move(buffers), .textures = std::move(textures)};
}

}
