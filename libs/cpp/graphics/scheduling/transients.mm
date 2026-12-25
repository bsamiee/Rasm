#include "graphics/scheduling/transients.hpp"

#pragma clang assume_nonnull begin

namespace graphics::scheduling {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr MTLResourceOptions pooled = MTLResourceStorageModePrivate | MTLResourceHazardTrackingModeUntracked;
constexpr auto shortest_buffer = 16UZ;

// --- [TYPES] ---------------------------------------------------------------------------

struct Block {
    std::size_t length;
    std::size_t alignment;
    Lifetime alive;
    std::function<id<MTLResource> _Nullable(id<MTLHeap>, std::size_t)> place;
    std::size_t offset{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto described(const Shape& shape, MTLResourceOptions options) -> MTLTextureDescriptor* {
    MTLTextureDescriptor* const made = [MTLTextureDescriptor new];
    made.textureType = shape.type.value_or(shape.extent.depth > 1U ? MTLTextureType3D : shape.slices > 0U ? MTLTextureType2DArray : MTLTextureType2D);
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

auto fits(id<MTLDevice> device, std::size_t length) -> bool { return device.currentAllocatedSize + length <= device.recommendedMaxWorkingSetSize; }

auto refusal(std::size_t length) -> std::string { return std::format("{} bytes do not fit in the memory of the GPU", length); }

auto block_of(id<MTLDevice> device, const Transient& request) -> Block {
    return request.content.visit<Block>(Overloaded{
        [&](const Shape& shape) {
            MTLTextureDescriptor* const descriptor = described(shape, pooled);
            const auto [length, alignment] = [device heapTextureSizeAndAlignWithDescriptor:descriptor];
            const auto place = [=](id<MTLHeap> heap, std::size_t offset) -> id<MTLResource> { return [heap newTextureWithDescriptor:descriptor offset:offset]; };
            return Block{.length = length, .alignment = alignment, .alive = request.alive, .place = place};
        },
        [&](std::size_t bytes) {
            const auto [length, alignment] = [device heapBufferSizeAndAlignWithLength:std::max(bytes, shortest_buffer) options:pooled];
            const auto place = [length](id<MTLHeap> heap, std::size_t offset) -> id<MTLResource> { return [heap newBufferWithLength:length options:pooled offset:offset]; };
            return Block{.length = length, .alignment = alignment, .alive = request.alive, .place = place};
        }
    });
}

auto pack(std::span<Block> blocks) -> void {
    auto largest = blocks | std::views::transform([](Block& block) static { return &block; }) | std::ranges::to<std::vector>();
    std::ranges::stable_sort(largest, std::ranges::greater{}, &Block::length);
    std::ranges::for_each(std::views::indices(largest.size()), [&](std::size_t rank) {
        auto& [length, alignment, alive, _, offset] = *largest[rank];
        const auto rivals = largest | std::views::take(rank) | std::views::filter([&](const Block* other) {
            return other->alive.first <= alive.last && alive.first <= other->alive.last;
        }) | std::ranges::to<std::vector>();
        const auto open = [&](std::size_t start) { return std::ranges::none_of(rivals, [&](const Block* other) { return other->offset < start + length && start < other->offset + other->length; }); };
        const auto after = rivals | std::views::transform([&](const Block* other) { return aligned(other->offset + other->length, alignment); }) | std::ranges::to<std::vector>();
        offset = open(0U) ? 0U : std::ranges::min(after | std::views::filter(open));
    });
}

}

// --- [RESOURCES] -----------------------------------------------------------------------

auto texture(id<MTLDevice> device, const Shape& shape, MTLResourceOptions options) -> Outcome<id<MTLTexture>> {
    MTLTextureDescriptor* const descriptor = described(shape, options);
    const auto length = [device heapTextureSizeAndAlignWithDescriptor:descriptor].size;
    return required<id<MTLTexture>>(fits(device, length) ? [device newTextureWithDescriptor:descriptor] : nil, nil, refusal(length), Cause::out_of_memory);
}

auto buffer(id<MTLDevice> device, std::size_t length, MTLResourceOptions options) -> Outcome<id<MTLBuffer>> {
    const bool roomy = length <= device.maxBufferLength && fits(device, length);
    return required<id<MTLBuffer>>(roomy ? [device newBufferWithLength:std::max(length, shortest_buffer) options:options] : nil, nil, refusal(length), Cause::out_of_memory);
}

auto buffer(id<MTLDevice> device, std::span<const std::byte> contents) -> Outcome<id<MTLBuffer>> {
    return buffer(device, contents.size(), MTLResourceStorageModeShared).transform([&](id<MTLBuffer> made) {
#pragma clang unsafe_buffer_usage begin
        std::ranges::copy(contents, static_cast<std::byte*>(made.contents));
#pragma clang unsafe_buffer_usage end
        return made;
    });
}

auto Transients::open(id<MTLDevice> device, std::span<const Transient> requests) -> Outcome<Transients> {
    auto blocks = requests | std::views::transform([device](const Transient& request) { return block_of(device, request); }) | std::ranges::to<std::vector>();
    pack(blocks);
    const auto length = std::ranges::fold_left(blocks, shortest_buffer, [](std::size_t held, const Block& block) static { return std::max(held, block.offset + block.length); });
    MTLHeapDescriptor* const descriptor = [MTLHeapDescriptor new];
    descriptor.type = MTLHeapTypePlacement;
    descriptor.resourceOptions = pooled;
    descriptor.size = length;
    return required<id<MTLHeap>>(fits(device, length) ? [device newHeapWithDescriptor:descriptor] : nil, nil, refusal(length), Cause::out_of_memory).and_then([&](id<MTLHeap> heap) {
        Transients made{.heap = heap, .resources = {}};
        return each(blocks, [&](const Block& block) {
            return required<id<MTLResource>>(block.place(heap, block.offset), nil, refusal(length), Cause::out_of_memory).transform([&](id<MTLResource> placed) { made.resources.push_back(placed); });
        }).transform([&] { return made; });
    });
}

}

#pragma clang assume_nonnull end
