#pragma once

#include <Metal/MTLPixelFormat.h>
#include <Metal/MTLTexture.h>
#include <Metal/MTLTypes.h>
#include <objc/objc.h>

#include <concepts>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <numeric>
#include <optional>
#include <span>
#include <type_traits>
#include <utility>
#include <variant>
#include <vector>

#include "outcome.hpp"
#include "queue.h"

#pragma clang assume_nonnull begin

namespace graphics::scheduling {

// --- [TYPES] ---------------------------------------------------------------------------

struct Memory {
    id<MTLDevice> device;
    scheduling_memory host{};

    auto room(std::uint64_t bytes) const -> std::uint64_t;
};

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
    id<MTLHeap> _Nullable heap{};
    std::vector<id<MTLResource>> resources{};
    std::uint64_t bytes{};

    static auto open(const Memory& memory, std::span<const Transient> requests) -> std::expected<Transients, Failure>;

    auto texture(std::size_t index) const -> id<MTLTexture> { return static_cast<id<MTLTexture>>(resources[index]); }

    auto buffer(std::size_t index) const -> id<MTLBuffer> { return static_cast<id<MTLBuffer>>(resources[index]); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto texture(const Memory& memory, const Shape& shape, MTLResourceOptions options = MTLResourceStorageModePrivate) -> std::expected<id<MTLTexture>, Failure>;

auto buffer(const Memory& memory, std::size_t length, MTLResourceOptions options = MTLResourceStorageModePrivate) -> std::expected<id<MTLBuffer>, Failure>;

auto buffer(const Memory& memory, std::span<const std::byte> contents) -> std::expected<id<MTLBuffer>, Failure>;

auto texture_of(id<MTLResource> _Nullable resource) -> id<MTLTexture> _Nullable;

auto buffer_of(id<MTLResource> _Nullable resource) -> id<MTLBuffer> _Nullable;

auto grants(id<MTLTexture> texture, MTLTextureUsage usage) -> bool;

auto view_of(id<MTLTexture> whole, std::uint32_t level, std::uint32_t plane) -> id<MTLTexture> _Nullable;

struct Storing {
    Memory memory;
    std::expected<void, Failure> outcome{};

    template <std::invocable Make>
    auto kept(Make make) -> std::invoke_result_t<Make>::value_type {
        auto made = std::move(outcome).and_then(std::move(make));
        const auto resource = made.value_or(nil);
        outcome = std::move(made).transform([](auto) static {});
        return resource;
    }

    auto image(const Shape& shape) -> id<MTLTexture> {
        return kept([&] { return texture(memory, shape); });
    }

    template <typename Item>
    auto room(std::size_t count, MTLResourceOptions options = MTLResourceStorageModePrivate) -> id<MTLBuffer> {
        return kept([&] { return buffer(memory, std::saturating_mul(std::max(count, 1UZ), sizeof(Item)), options); });
    }

    template <std::ranges::contiguous_range Items>
    auto copy(const Items& items) -> id<MTLBuffer> {
        return std::ranges::empty(items) ? room<std::ranges::range_value_t<Items>>(0U, MTLResourceStorageModeShared) : kept([&] { return buffer(memory, std::as_bytes(std::span{items})); });
    }
};

}

#pragma clang assume_nonnull end
