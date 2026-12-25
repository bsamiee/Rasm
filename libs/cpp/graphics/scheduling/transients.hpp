#pragma once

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

struct Block {
    std::size_t length;
    std::size_t alignment;
    Lifetime alive{};
};

struct Packing {
    std::vector<std::size_t> offsets;
    std::size_t length;
};

struct Transient {
    std::variant<Shape, std::size_t> content;
    Lifetime alive{};
};

class Transients {
public:
    static auto open(id<MTLDevice> device, std::span<const Transient> requests) -> Outcome<Transients>;

    auto texture(std::size_t index) const -> id<MTLTexture> { return static_cast<id<MTLTexture>>(resources_[index]); }

    auto buffer(std::size_t index) const -> id<MTLBuffer> { return static_cast<id<MTLBuffer>>(resources_[index]); }

    auto length() const -> std::size_t { return heap_.size; }

private:
    Transients(id<MTLHeap> heap, std::vector<id<MTLResource>> resources)
        : heap_{heap}, resources_{std::move(resources)} {}

    id<MTLHeap> heap_;
    std::vector<id<MTLResource>> resources_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto texture(id<MTLDevice> device, const Shape& shape, MTLResourceOptions options = MTLResourceStorageModePrivate) -> Outcome<id<MTLTexture>>;

auto buffer(id<MTLDevice> device, std::size_t length, MTLResourceOptions options = MTLResourceStorageModePrivate) -> Outcome<id<MTLBuffer>>;

auto buffer(id<MTLDevice> device, std::span<const std::byte> contents) -> Outcome<id<MTLBuffer>>;

auto packed(std::span<const Block> blocks) -> Packing;

}

#pragma clang assume_nonnull end
