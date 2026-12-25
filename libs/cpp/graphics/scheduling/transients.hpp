#pragma once

#include <Metal/MTLPixelFormat.h>
#include <Metal/MTLTexture.h>
#include <Metal/MTLTypes.h>
#include <objc/objc.h>

#include <cstddef>
#include <limits>
#include <optional>
#include <span>
#include <variant>
#include <vector>

#include "graphics/scheduling/outcome.hpp"

#pragma clang assume_nonnull begin

namespace graphics::scheduling {

// --- [TYPES] ---------------------------------------------------------------------------

struct Shape {
    MTLPixelFormat format;
    MTLSize extent;
    std::size_t levels{1U};
    std::size_t slices{};
    MTLTextureUsage usage{MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite};
    std::optional<MTLTextureType> type{};
};

struct Lifetime {
    std::size_t first{};
    std::size_t last{std::numeric_limits<std::size_t>::max()};
};

struct Transient {
    std::variant<Shape, std::size_t> content;
    Lifetime alive{};
};

struct Transients {
    id<MTLHeap> heap;
    std::vector<id<MTLResource>> resources;

    static auto open(id<MTLDevice> device, std::span<const Transient> requests) -> std::expected<Transients, Failure>;

    auto texture(std::size_t index) const -> id<MTLTexture> { return static_cast<id<MTLTexture>>(resources[index]); }

    auto buffer(std::size_t index) const -> id<MTLBuffer> { return static_cast<id<MTLBuffer>>(resources[index]); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto texture(id<MTLDevice> device, const Shape& shape, MTLResourceOptions options = MTLResourceStorageModePrivate) -> std::expected<id<MTLTexture>, Failure>;

auto buffer(id<MTLDevice> device, std::size_t length, MTLResourceOptions options = MTLResourceStorageModePrivate) -> std::expected<id<MTLBuffer>, Failure>;

auto buffer(id<MTLDevice> device, std::span<const std::byte> contents) -> std::expected<id<MTLBuffer>, Failure>;

}

#pragma clang assume_nonnull end
