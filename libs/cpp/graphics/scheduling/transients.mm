#include "transients.hxx"

#include <functional>
#include <iterator>
#include <memory>

#include "data/outcomes/overloaded.hxx"
#include "data/outcomes/traversal.hxx"

#include "associations.hxx"

#pragma clang assume_nonnull begin

namespace graphics::scheduling {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr MTLResourceOptions transient_options = MTLResourceStorageModePrivate | MTLResourceHazardTrackingModeUntracked;

// --- [TYPES] ---------------------------------------------------------------------------

struct Heap_block {
    std::variant<MTLTextureDescriptor*, std::size_t> spec;
    MTLSizeAndAlign layout;
    Lifetime alive;
    std::size_t offset{};

    auto end() const -> std::size_t { return std::saturating_add(offset, layout.size); }

    auto place(id<MTLHeap> heap) const -> id<MTLResource> _Nullable {
        return spec.visit<id<MTLResource> _Nullable>(data::outcomes::Overloaded{
            [&](MTLTextureDescriptor* descriptor) { return [heap newTextureWithDescriptor:descriptor offset:offset]; },
            [&](std::size_t wanted) { return [heap newBufferWithLength:wanted options:transient_options offset:offset]; }
        });
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [HEAP_PLACEMENT]

auto describe_heap_block(id<MTLDevice> device, const Transient& request) -> Heap_block {
    return request.content.visit<Heap_block>(data::outcomes::Overloaded{
        [&](const Shape& shape) {
            MTLTextureDescriptor* const descriptor = describe(shape, transient_options);
            return Heap_block{.spec = descriptor, .layout = [device heapTextureSizeAndAlignWithDescriptor:descriptor], .alive = request.alive};
        },
        [&](std::size_t bytes) {
            const auto wanted = std::max(bytes, minimum_buffer_length);
            const auto layout = wanted <= device.maxBufferLength ? [device heapBufferSizeAndAlignWithLength:wanted options:transient_options] : MTLSizeAndAlign{};
            return Heap_block{.spec = wanted, .layout = layout, .alive = request.alive};
        }
    });
}

auto pack(std::span<Heap_block> blocks) -> std::size_t {
    auto order = blocks | std::views::transform([](Heap_block& block) static { return std::ref(block); }) | std::ranges::to<std::vector>();
    std::ranges::stable_sort(order, std::ranges::greater{}, [](const Heap_block& block) static { return block.layout.size; });
    std::ranges::for_each(std::views::iota(order.begin(), order.end()), [&](auto current) {
        auto& block = current->get();
        const auto placed = std::ranges::subrange{order.begin(), current};
        block.offset = std::ranges::fold_left(placed, 0UZ, [&](std::size_t start, const Heap_block& other) {
            const bool live = other.alive.first <= block.alive.last && block.alive.first <= other.alive.last;
            return live && other.offset < std::saturating_add(start, block.layout.size) && start < other.end() ? aligned(other.end(), block.layout.align) : start;
        });
        std::ranges::rotate(std::ranges::upper_bound(placed, block.offset, {}, &Heap_block::offset), current, std::ranges::next(current));
    });
    return std::ranges::fold_left(blocks | std::views::transform(&Heap_block::end), minimum_buffer_length, std::ranges::max);
}

}

// --- [CACHES]

Memory::Registration::Registration(const Memory& memory, Cache cache)
    : caches_{memory.caches}, entry_{scheduling_storage(sizeof(Entry))} {
    std::construct_at(static_cast<Entry*>(entry_.mutableBytes), cache);
    @synchronized(caches_) {
        [caches_ addObject:entry_];
    }
}

Memory::Registration::~Registration() {
    @synchronized(caches_) {
        [caches_ removeObjectIdenticalTo:entry_];
    }
    @synchronized(entry_) {
        static_cast<Entry*>(entry_.mutableBytes)->cache.context = nullptr;
    }
}

auto Memory::trim() const -> void {
    std::ranges::for_each(filled(caches), [](NSMutableArray<NSMutableData*>* list) static {
        NSMutableData* const gate = scheduling_associated(list, @selector(schedulingCacheSweep), ^{
            NSMutableData* const storage = scheduling_storage(sizeof(Sweep));
            std::construct_at(static_cast<Sweep*>(storage.mutableBytes));
            return storage;
        });
        NSArray<NSMutableData*>* entries = nil;
        @synchronized(list) {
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
    const auto wanted = std::max(length, minimum_buffer_length);
    return memory.allocate<id<MTLBuffer>>(wanted, [&] { return [memory.device newBufferWithLength:wanted options:options]; }, wanted <= memory.device.maxBufferLength);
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
    auto blocks = requests | std::views::transform([&](const Transient& request) { return describe_heap_block(memory.device, request); }) | std::ranges::to<std::vector>();
    MTLHeapDescriptor* const descriptor = [MTLHeapDescriptor new];
    descriptor.type = MTLHeapTypePlacement;
    descriptor.resourceOptions = transient_options;
    descriptor.size = std::ranges::all_of(blocks, [](const Heap_block& block) static { return block.layout.size > 0U && block.layout.align > 0U; }) ? pack(blocks) : 0UZ;
    return memory.allocate<id<MTLHeap>>(descriptor.size, [&] { return [memory.device newHeapWithDescriptor:descriptor]; }).and_then([&](id<MTLHeap> heap) {
        return data::outcomes::traverse(blocks, [&](const Heap_block& block) {
            return required<id<MTLResource>>(block.place(heap), "a heap holds no more resources", Cause::out_of_memory);
        }).transform([&](std::vector<id<MTLResource>> resources) { return Transients{.heap = heap, .resources = std::move(resources), .bytes = descriptor.size}; });
    });
}

}

#pragma clang assume_nonnull end
