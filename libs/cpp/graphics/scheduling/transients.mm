#include "graphics/scheduling/transients.hpp"

#pragma clang assume_nonnull begin

namespace graphics::scheduling {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr MTLResourceOptions pooled = MTLResourceStorageModePrivate | MTLResourceHazardTrackingModeUntracked;
constexpr auto shortest_buffer = 16UZ;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto described(const Shape& shape, MTLResourceOptions options) -> MTLTextureDescriptor* {
    MTLTextureDescriptor* const made = [MTLTextureDescriptor new];
    made.textureType = shape.extent.depth > 1U ? MTLTextureType3D : shape.slices > 0U ? MTLTextureType2DArray : MTLTextureType2D;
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

auto refusal(std::size_t length) -> std::string { return std::format("{} bytes do not fit in the memory of the GPU", length); }

auto block_of(id<MTLDevice> device, const Transient& request) -> Block {
    const auto [length, alignment] = request.content.visit(Overloaded{
        [&](const Shape& shape) { return [device heapTextureSizeAndAlignWithDescriptor:described(shape, pooled)]; },
        [&](std::size_t bytes) { return [device heapBufferSizeAndAlignWithLength:std::max(bytes, shortest_buffer) options:pooled]; }
    });
    return {.length = length, .alignment = alignment, .alive = request.alive};
}

auto placed(id<MTLHeap> heap, const Transient& request, std::size_t offset) -> id<MTLResource> _Nullable {
    return request.content.visit<id<MTLResource>>(Overloaded{
        [&](const Shape& shape) { return [heap newTextureWithDescriptor:described(shape, pooled) offset:offset]; },
        [&](std::size_t bytes) { return [heap newBufferWithLength:std::max(bytes, shortest_buffer) options:pooled offset:offset]; }
    });
}

}

auto packed(std::span<const Block> blocks) -> Packing {
    auto largest = std::views::indices(blocks.size()) | std::ranges::to<std::vector>();
    std::ranges::stable_sort(largest, std::ranges::greater{}, [&](std::size_t index) { return blocks[index].length; });
    Packing made{.offsets = std::vector<std::size_t>(blocks.size()), .length = 0U};
    std::vector<std::size_t> settled{};
    std::ranges::for_each(largest, [&](std::size_t index) {
        const auto& [length, alignment, alive] = blocks[index];
        const auto start = std::ranges::fold_left(settled, 0UZ, [&](std::size_t from, std::size_t other) {
            const auto begin = made.offsets[other];
            const bool together = blocks[other].alive.first <= alive.last && alive.first <= blocks[other].alive.last;
            return together && begin < from + length ? std::max(from, aligned(begin + blocks[other].length, alignment)) : from;
        });
        made.offsets[index] = start;
        made.length = std::max(made.length, start + length);
        settled.insert(std::ranges::upper_bound(settled, start, {}, [&](std::size_t other) { return made.offsets[other]; }), index);
    });
    return made;
}

// --- [RESOURCES] -----------------------------------------------------------------------

auto texture(id<MTLDevice> device, const Shape& shape, MTLResourceOptions options) -> Outcome<id<MTLTexture>> {
    MTLTextureDescriptor* const descriptor = described(shape, options);
    const auto made = [device newTextureWithDescriptor:descriptor];
    return made != nil ? Outcome<id<MTLTexture>>{made} : failure(Cause::out_of_memory, refusal([device heapTextureSizeAndAlignWithDescriptor:descriptor].size));
}

auto buffer(id<MTLDevice> device, std::size_t length, MTLResourceOptions options) -> Outcome<id<MTLBuffer>> {
    return required<id<MTLBuffer>>([device newBufferWithLength:std::max(length, shortest_buffer) options:options], nil, refusal(length), Cause::out_of_memory);
}

auto buffer(id<MTLDevice> device, std::span<const std::byte> contents) -> Outcome<id<MTLBuffer>> {
    return contents.empty() ? buffer(device, shortest_buffer, MTLResourceStorageModeShared)
                            : required<id<MTLBuffer>>([device newBufferWithBytes:contents.data() length:contents.size() options:MTLResourceStorageModeShared], nil, refusal(contents.size()), Cause::out_of_memory);
}

auto Transients::open(id<MTLDevice> device, std::span<const Transient> requests) -> Outcome<Transients> {
    const auto packing = packed(requests | std::views::transform([device](const Transient& request) { return block_of(device, request); }) | std::ranges::to<std::vector>());
    MTLHeapDescriptor* const descriptor = [MTLHeapDescriptor new];
    descriptor.type = MTLHeapTypePlacement;
    descriptor.resourceOptions = pooled;
    descriptor.size = std::max(packing.length, shortest_buffer);
    const auto refused = refusal(packing.length);
    return required<id<MTLHeap>>([device newHeapWithDescriptor:descriptor], nil, refused, Cause::out_of_memory).and_then([&](id<MTLHeap> heap) {
        std::vector<id<MTLResource>> resources{};
        return each(std::views::zip(requests, packing.offsets), [&](const auto& pair) {
            const auto& [request, offset] = pair;
            return required<id<MTLResource>>(placed(heap, request, offset), nil, refused, Cause::out_of_memory).transform([&](id<MTLResource> made) { resources.push_back(made); });
        }).transform([&] { return Transients{heap, std::move(resources)}; });
    });
}

}

#pragma clang assume_nonnull end
