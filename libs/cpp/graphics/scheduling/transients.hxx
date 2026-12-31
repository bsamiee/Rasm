#pragma once

#include <algorithm>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <format>
#include <limits>
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
#include <type_traits>
#include <utility>
#include <variant>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/parameters/vectors.h"

#include "errors.hxx"
#include "objects.hxx"
#include "queue.h"

#ifdef __OBJC__
#include <bit>
#include <string_view>

#import <IOSurface/IOSurfaceObjC.h>

#include "data/outcomes/traversal.hxx"
#else
#include <memory>
#include <mutex>
#endif

#pragma clang assume_nonnull begin

namespace graphics::scheduling {

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr auto minimum_buffer_length = sizeof(simd_uint4);

// --- [TYPES] ---------------------------------------------------------------------------

struct Memory {
    struct Cache {
        void* _Nullable context;
        void (*release)(void*) noexcept;
    };

private:
    struct Entry {
        Cache cache;
#ifndef __OBJC__
        std::recursive_mutex lock{};
#endif

        auto trim() const -> void {
            std::ranges::for_each(filled(cache.context), [&](void* owner) { cache.release(owner); });
        }
    };

public:
    id<MTLDevice> device;
    scheduling_memory host{};
#ifdef __OBJC__
    NSMutableArray<NSMutableData*>* _Nullable caches{};
#else
    struct Caches;
    std::shared_ptr<Caches> caches{};
#endif

    class Registration {
    public:
        Registration(const Memory& memory, Cache cache);
        Registration(Registration&&) = delete("the queue names this cache until its registration ends");
        ~Registration();

    private:
        decltype(Memory::caches) caches_;
#ifdef __OBJC__
        NSMutableData* entry_;
#else
        std::shared_ptr<Entry> entry_;
#endif
    };

    auto room(std::uint64_t bytes) const -> std::uint64_t {
        return host.room != nullptr ? host.room(host.context, bytes) : std::saturating_sub<std::uint64_t>(device.recommendedMaxWorkingSetSize, device.currentAllocatedSize);
    }

    template <typename Object>
    auto allocate(std::uint64_t length, std::invocable auto make, bool feasible = true) const -> std::expected<Object, Failure> {
        const auto attempt = [&] { return filled<Object>(length <= room(length) ? make() : nil); };
        const auto retry = [&] {
            trim();
            return attempt();
        };
        auto made = feasible && length > 0U ? attempt().or_else(retry) : std::nullopt;
        return made ? std::expected<Object, Failure>{*std::move(made)} : failure(Cause::out_of_memory, std::format("{} bytes do not fit in memory", length));
    }

private:
    struct Sweep {
        std::optional<std::monostate> available{std::in_place};

        auto run(auto visit) -> void {
            available = std::exchange(available, std::nullopt).transform([&](std::monostate turn) {
                visit();
                return turn;
            });
        }
    };

    auto trim() const -> void;
};

#ifdef __OBJC__

struct Extent {
    NSUInteger width;
    NSUInteger height;

    static auto of(id<MTLTexture> _Nullable image) -> Extent { return {.width = image.width, .height = image.height}; }

    auto operator==(const Extent&) const noexcept -> bool = default;

    auto accepts(id<MTLTexture> _Nullable image, id<MTLDevice> device, std::string_view field, bool needed = true) const -> std::expected<void, Failure> {
        return valid(
            {{.holds = image != nil || !needed, .cause = Cause::missing, .reason = "is missing", .control = field},
                {.holds = image == nil || image.device == device, .reason = "belongs to another device", .control = field},
                {.holds = image == nil || (image.textureType == MTLTextureType2D && !image.framebufferOnly && image.storageMode != MTLStorageModeMemoryless),
                    .reason = "must be a two-dimensional texture that can be copied",
                    .control = field},
                {.holds = image == nil || of(image) == *this, .reason = "differs in size from the pictures it goes with", .control = field}});
    }
};

struct Placement {
    id<MTLAllocation> allocation;
    id<MTLAllocation> root;
    NSRange heaped{};
    NSRange mapped{};
    IOSurfaceID surface{};

    static auto of(id<MTLAllocation> resource) -> Placement {
        const auto root = data::outcomes::iterate(resource, [](id<MTLAllocation> held) static {
            const id<MTLTexture> texture = [held respondsToSelector:@selector(parentTexture)] ? static_cast<id<MTLTexture>>(held) : nil;
            const id<MTLResource> parent = texture.parentTexture;
            return filled<id<MTLAllocation>>(parent != nil ? parent : texture.buffer);
        });
        const id<MTLResource> placed = [root respondsToSelector:@selector(heap)] ? static_cast<id<MTLResource>>(root) : nil;
        const id<MTLHeap> heap = placed.heap;
        const id<MTLBuffer> backing = [root conformsToProtocol:@protocol(MTLBuffer)] ? static_cast<id<MTLBuffer>>(root) : nil;
        const id<MTLTexture> texture = [root respondsToSelector:@selector(iosurface)] ? static_cast<id<MTLTexture>>(root) : nil;
        return {
            .allocation = heap != nil ? static_cast<id<MTLAllocation>>(heap) : root,
            .root = root,
            .heaped = heap != nil && heap.type == MTLHeapTypePlacement ? NSMakeRange(placed.heapOffset, placed.allocatedSize) : NSRange{},
            .mapped = backing != nil && backing.storageMode == MTLStorageModeShared ? NSMakeRange(std::bit_cast<std::uintptr_t>(backing.contents), backing.length) : NSRange{},
            .surface = ((__bridge IOSurface*)texture.iosurface).surfaceID
        };
    }

    auto identity() const -> std::uintptr_t { return surface != 0U ? surface : std::bit_cast<std::uintptr_t>((__bridge const void*)allocation); }

    auto overlaps(const Placement& other) const -> bool {
        return root == other.root || (surface != 0U && surface == other.surface) || (allocation == other.allocation && NSIntersectionRange(heaped, other.heaped).length != 0U)
               || NSIntersectionRange(mapped, other.mapped).length != 0U;
    }
};

#endif

struct Shape {
    MTLPixelFormat format{};
    MTLSize extent{};
    std::size_t levels{1U};
    std::size_t slices{};
    MTLTextureUsage usage{MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite};
    std::optional<MTLTextureType> type{};

    constexpr auto texture_type() const -> MTLTextureType { return type.value_or(extent.depth > 1U ? MTLTextureType3D : slices > 0U ? MTLTextureType2DArray : MTLTextureType2D); }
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

    auto image(const Shape& shape, MTLResourceOptions options = MTLResourceStorageModePrivate) -> id<MTLTexture>;

    template <typename Item>
    auto room(std::size_t count, MTLResourceOptions options = MTLResourceStorageModePrivate) -> id<MTLBuffer>;

    template <std::ranges::contiguous_range Items>
    auto copy(const Items& items) -> id<MTLBuffer>;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto texture(const Memory& memory, const Shape& shape, MTLResourceOptions options = MTLResourceStorageModePrivate) -> std::expected<id<MTLTexture>, Failure>;
auto buffer(const Memory& memory, std::size_t length, MTLResourceOptions options = MTLResourceStorageModePrivate) -> std::expected<id<MTLBuffer>, Failure>;

inline auto buffer(const Memory& memory, std::span<const std::byte> contents) -> std::expected<id<MTLBuffer>, Failure> {
    return buffer(memory, contents.size(), MTLResourceStorageModeShared).transform([&](id<MTLBuffer> made) {
        std::ranges::copy(contents, data::outcomes::borrowed(static_cast<std::byte*>(made.contents), made.length).begin());
        return made;
    });
}

auto texture_of(id<MTLResource> _Nullable resource) -> id<MTLTexture> _Nullable;
auto buffer_of(id<MTLResource> _Nullable resource) -> id<MTLBuffer> _Nullable;
auto grants(id<MTLTexture> texture, MTLTextureUsage usage) -> bool;
auto aliases(id<MTLAllocation> _Nullable first, id<MTLAllocation> _Nullable second) -> bool;
auto view_of(id<MTLTexture> whole, std::uint32_t level, std::uint32_t plane) -> id<MTLTexture> _Nullable;

inline auto Storing::image(const Shape& shape, MTLResourceOptions options) -> id<MTLTexture> {
    return kept([&] { return texture(memory, shape, options); });
}

template <typename Item>
inline auto Storing::room(std::size_t count, MTLResourceOptions options) -> id<MTLBuffer> {
    return kept([&] { return buffer(memory, std::saturating_mul(std::max(count, 1UZ), sizeof(Item)), options); });
}

template <std::ranges::contiguous_range Items>
inline auto Storing::copy(const Items& items) -> id<MTLBuffer> {
    return std::ranges::empty(items) ? room<std::ranges::range_value_t<Items>>(0U, MTLResourceStorageModeShared) : kept([&] { return buffer(memory, std::as_bytes(std::span{items})); });
}

#ifdef __OBJC__

inline auto describe(const Shape& shape, MTLResourceOptions options) -> MTLTextureDescriptor* {
    MTLTextureDescriptor* const made = [MTLTextureDescriptor new];
    made.textureType = shape.texture_type();
    made.pixelFormat = shape.format;
    made.width = shape.extent.width;
    made.height = shape.extent.height;
    made.depth = shape.extent.depth;
    made.arrayLength = std::max(shape.slices, 1UZ);
    made.mipmapLevelCount = shape.levels;
    made.usage = shape.usage;
    made.resourceOptions = options;
    return made;
}

inline auto texture(const Memory& memory, const Shape& shape, MTLResourceOptions options) -> std::expected<id<MTLTexture>, Failure> {
    MTLTextureDescriptor* const descriptor = describe(shape, options);
    return memory.allocate<id<MTLTexture>>([memory.device heapTextureSizeAndAlignWithDescriptor:descriptor].size, [&] { return [memory.device newTextureWithDescriptor:descriptor]; });
}

inline auto grants(id<MTLTexture> texture, MTLTextureUsage usage) -> bool { return texture.usage == MTLTextureUsageUnknown || (texture.usage & usage) == usage; }

inline auto aliases(id<MTLAllocation> _Nullable first, id<MTLAllocation> _Nullable second) -> bool {
    const auto left = filled(first);
    const auto right = filled(second);
    return left && right && (first == second || Placement::of(*left).overlaps(Placement::of(*right)));
}

#endif

}

#pragma clang assume_nonnull end
