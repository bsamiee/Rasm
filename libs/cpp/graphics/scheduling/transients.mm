#include "transients.hxx"

#include <objc/runtime.h>

#include <functional>
#include <memory>

#include "data/outcomes/overloaded.hxx"
#include "data/outcomes/traversal.hxx"

#pragma clang assume_nonnull begin

namespace graphics::scheduling {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr MTLResourceOptions transient_options = MTLResourceStorageModePrivate | MTLResourceHazardTrackingModeUntracked;
constexpr auto minimum_buffer_length = 16UZ;

// --- [TYPES] ---------------------------------------------------------------------------

struct Heap_block {
    std::size_t length;
    std::size_t alignment;
    Lifetime alive;
    std::function<id<MTLResource> _Nullable(id<MTLHeap>, std::size_t)> place;
    std::size_t offset{};

    auto end() const -> std::size_t { return std::saturating_add(offset, length); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [HEAP_PLACEMENT]

auto describe_heap_block(id<MTLDevice> device, const Transient& request) -> Heap_block {
    return request.content.visit<Heap_block>(data::outcomes::Overloaded{
        [&](const Shape& shape) {
            MTLTextureDescriptor* const descriptor = describe(shape, transient_options);
            const auto [length, alignment] = [device heapTextureSizeAndAlignWithDescriptor:descriptor];
            const auto place = [=](id<MTLHeap> heap, std::size_t offset) { return [heap newTextureWithDescriptor:descriptor offset:offset]; };
            return Heap_block{.length = length, .alignment = alignment, .alive = request.alive, .place = place};
        },
        [&](std::size_t bytes) {
            const auto wanted = std::max(bytes, minimum_buffer_length);
            const auto [length, alignment] = wanted <= device.maxBufferLength ? [device heapBufferSizeAndAlignWithLength:wanted options:transient_options] : MTLSizeAndAlign{};
            const auto place = [wanted](id<MTLHeap> heap, std::size_t offset) { return [heap newBufferWithLength:wanted options:transient_options offset:offset]; };
            return Heap_block{.length = length, .alignment = alignment, .alive = request.alive, .place = place};
        }
    });
}

auto pack(std::span<Heap_block> blocks) -> void {
    auto largest = blocks | std::views::transform([](Heap_block& block) static { return std::ref(block); }) | std::ranges::to<std::vector>();
    std::ranges::stable_sort(largest, std::ranges::greater{}, &Heap_block::length);
    std::ranges::for_each(std::views::indices(largest.size()), [&](std::size_t rank) {
        auto& block = largest[rank].get();
        const auto overlapping_lifetimes = largest | std::views::take(rank) | std::views::filter([&](const Heap_block& other) {
            return other.alive.first <= block.alive.last && block.alive.first <= other.alive.last;
        }) | std::ranges::to<std::vector>();
        const auto open = [&](std::size_t start) {
            return std::ranges::none_of(overlapping_lifetimes, [&](const Heap_block& other) { return other.offset < std::saturating_add(start, block.length) && start < other.end(); });
        };
        const auto after = overlapping_lifetimes | std::views::transform([&](const Heap_block& other) { return aligned(other.end(), block.alignment); });
        block.offset = open(0U) ? 0U : std::ranges::min(after | std::views::filter(open));
    });
}

}

// --- [CACHES]

Memory::Registration::Registration(const Memory& memory, void* context, void (*release)(void*) noexcept)
    : caches_{memory.caches}, entry_{static_cast<NSMutableData* _Nonnull>([NSMutableData dataWithLength:sizeof(Entry)])} {
    std::construct_at(static_cast<Entry*>(entry_.mutableBytes), context, release);
    @synchronized(caches_) {
        [caches_ addObject:entry_];
    }
}

Memory::Registration::~Registration() {
    @synchronized(caches_) {
        [caches_ removeObjectIdenticalTo:entry_];
    }
    @synchronized(entry_) {
        static_cast<Entry*>(entry_.mutableBytes)->context = nullptr;
    }
}

auto Memory::trim() const -> void {
    std::ranges::for_each(filled(caches), [](NSMutableArray<NSMutableData*>* list) static {
        const SEL key = sel_registerName("schedulingCacheSweep");
        const auto opened = [&] {
            NSMutableData* const gate = [NSMutableData dataWithLength:sizeof(Sweep)];
            std::construct_at(static_cast<Sweep*>(gate.mutableBytes));
            objc_setAssociatedObject(list, key, gate, OBJC_ASSOCIATION_RETAIN);
            return gate;
        };
        NSMutableData* gate = nil;
        NSArray<NSMutableData*>* entries = nil;
        @synchronized(list) {
            NSMutableData* const held = objc_getAssociatedObject(list, key);
            gate = held != nil ? held : opened();
            entries = [list copy];
        }
        @synchronized(gate) {
            static_cast<Sweep*>(gate.mutableBytes)->run([&] {
                [entries enumerateObjectsUsingBlock:[](NSMutableData* entry, NSUInteger, BOOL*) {
                    @synchronized(entry) {
                        static_cast<Entry*>(entry.mutableBytes)->trim();
                    }
                }];
            });
        }
    });
}

// --- [RESOURCE_ALLOCATION]

auto buffer(const Memory& memory, std::size_t length, MTLResourceOptions options) -> std::expected<id<MTLBuffer>, Failure> {
    const auto device = memory.device;
    const auto wanted = std::max(length, minimum_buffer_length);
    return memory.allocate<id<MTLBuffer>>(wanted, [&] { return wanted <= device.maxBufferLength ? [device newBufferWithLength:wanted options:options] : nil; });
}

auto buffer(const Memory& memory, std::span<const std::byte> contents) -> std::expected<id<MTLBuffer>, Failure> {
    return buffer(memory, contents.size(), MTLResourceStorageModeShared).transform([&](id<MTLBuffer> made) {
#pragma clang unsafe_buffer_usage begin
        std::ranges::copy(contents, static_cast<std::byte*>(made.contents));
#pragma clang unsafe_buffer_usage end
        return made;
    });
}

auto texture_of(id<MTLResource> _Nullable resource) -> id<MTLTexture> _Nullable { return [resource conformsToProtocol:@protocol(MTLTexture)] ? static_cast<id<MTLTexture>>(resource) : nil; }

auto buffer_of(id<MTLResource> _Nullable resource) -> id<MTLBuffer> _Nullable { return [resource conformsToProtocol:@protocol(MTLBuffer)] ? static_cast<id<MTLBuffer>>(resource) : nil; }

auto view_of(id<MTLTexture> whole, std::uint32_t level, std::uint32_t plane) -> id<MTLTexture> _Nullable {
    return [whole newTextureViewWithPixelFormat:whole.pixelFormat
                                    textureType:(plane != 0U ? MTLTextureType2D : whole.textureType)
                                         levels:(level != 0U ? NSMakeRange(level - 1U, 1U) : NSMakeRange(0U, whole.mipmapLevelCount))
                                         slices:(plane != 0U ? NSMakeRange(plane - 1U, 1U) : NSMakeRange(0U, whole.arrayLength))];
}

auto Transients::open(const Memory& memory, std::span<const Transient> requests) -> std::expected<Transients, Failure> {
    const auto device = memory.device;
    auto blocks = requests | std::views::transform([device](const Transient& request) { return describe_heap_block(device, request); }) | std::ranges::to<std::vector>();
    const auto packed = [&] {
        pack(blocks);
        return std::ranges::fold_left(blocks, minimum_buffer_length, [](std::size_t held, const Heap_block& block) static { return std::max(held, block.end()); });
    };
    const auto length = std::ranges::all_of(blocks, [](const Heap_block& block) static { return block.length > 0U && block.alignment > 0U; }) ? packed() : 0UZ;
    MTLHeapDescriptor* const descriptor = [MTLHeapDescriptor new];
    descriptor.type = MTLHeapTypePlacement;
    descriptor.resourceOptions = transient_options;
    descriptor.size = length;
    return memory.allocate<id<MTLHeap>>(length, [&] { return [device newHeapWithDescriptor:descriptor]; }).and_then([&](id<MTLHeap> heap) {
        Transients made{.heap = heap, .bytes = length};
        return data::outcomes::each(blocks, [&](const Heap_block& block) {
            return required<id<MTLResource>>(block.place(heap, block.offset), nil, "a heap holds no more resources", Cause::out_of_memory).transform([&](id<MTLResource> placed) {
                made.resources.push_back(placed);
            });
        }).transform([&] { return made; });
    });
}

}

#pragma clang assume_nonnull end
