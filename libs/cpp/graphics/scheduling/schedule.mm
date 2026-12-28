#include "schedule.hpp"

#import <IOSurface/IOSurfaceObjC.h>
#include <objc/runtime.h>

#include <algorithm>
#include <bit>
#include <cmath>
#include <limits>

#include "graphics/shading/kernel.h"
#include "transients.hpp"

#pragma clang assume_nonnull begin

namespace graphics::scheduling {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto constant_bytes = 1UZ << 18U;
constexpr auto constant_alignment = 16UZ;
constexpr auto inline_limit = 4UZ << 10U;
constexpr auto fill_unit = 64UZ << 10U;
constexpr auto copied_rows = 240UZ;
constexpr auto clock_version = 1U;
constexpr MTLStages work_stages = MTLStageDispatch | MTLStageBlit | MTLStageAccelerationStructure;
constexpr MTL4VisibilityOptions every_write = MTL4VisibilityOptionDevice | MTL4VisibilityOptionResourceAlias;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [ACCESSES]

enum class Conflict : std::uint8_t { none, shared, aliased };

struct Storage {
    id<MTLAllocation> resource;
    id<MTLAllocation> allocation;
    id<MTLAllocation> root;
    NSRange placement{};
    NSRange mapped{};
    IOSurfaceID surface{};
    bool written{};
    std::size_t step{};
    bool ordered{};

    auto identity() const -> std::uintptr_t { return surface != 0U ? surface : std::bit_cast<std::uintptr_t>((__bridge const void*)allocation); }

    auto overlaps(const Storage& other) const -> bool {
        return root == other.root || (surface != 0U && surface == other.surface) || (allocation == other.allocation && NSIntersectionRange(placement, other.placement).length != 0U)
               || NSIntersectionRange(mapped, other.mapped).length != 0U;
    }

    auto conflict(const Storage& later) const -> Conflict {
        const bool dependent = step != later.step && (written || later.written) && overlaps(later);
        const auto found = root == later.root ? (ordered ? Conflict::none : Conflict::shared) : Conflict::aliased;
        return dependent ? found : Conflict::none;
    }
};

struct History {
    std::vector<Storage> touched{};

    auto follow(std::span<const Storage> accesses) -> Conflict;
};

// --- [MEMORY]

struct Residents {
    std::map<std::uintptr_t, std::uint64_t> sizes{};
    std::uint64_t bytes{};

    auto add(std::uintptr_t identity, std::uint64_t size) -> void { bytes += sizes.try_emplace(identity, size).second ? size : 0U; }

    auto add(const Storage& storage) -> void { add(storage.identity(), storage.allocation.allocatedSize); }

    auto with(std::span<const Storage> accesses) const -> std::uint64_t {
        Residents added{};
        std::ranges::for_each(accesses | std::views::filter([&](const Storage& storage) { return !sizes.contains(storage.identity()); }), [&](const Storage& storage) { added.add(storage); });
        return bytes + added.bytes;
    }
};

// --- [TIMING]

struct Workload {
    double work{};
    double predicted{};
    double largest{};
    std::size_t dispatches{};
};

}

struct Command_slot {
    id<MTL4CommandAllocator> _Nullable allocator{};
    id<MTL4CommandBuffer> _Nullable commands{};
    id<MTLResidencySet> resident;
    id<MTL4ArgumentTable> table;
    id<MTLBuffer> constants;
    dispatch_group_t commit_returned{dispatch_group_create()};
    dispatch_semaphore_t gpu_completed{dispatch_semaphore_create(0)};
    id<MTL4ComputeCommandEncoder> _Nullable encoder{};
    std::size_t constant_offset{};
    History history{};
    NSMutableSet<id<MTLAllocation>>* resources{[NSMutableSet new]};
    std::vector<std::function<void()>> encodings{};
    Residents own{};
    Residents in_flight{};
    std::map<std::shared_ptr<Timing>, Workload> workloads{};
    double predicted_duration{};
    std::shared_ptr<std::expected<void, Failure>> completion_result{};
    id<MTL4CommandQueue> _Nullable queue{};
    NSMutableData* _Nullable clock{};
    id _Nullable backing{};
    std::chrono::steady_clock::time_point submitted{};
    std::chrono::steady_clock::time_point completed{};
    std::optional<double> seconds{};
    NSError* _Nullable error{};
    std::expected<void, Failure> commit_result{};
    scheduling_pace pace{};
    bool timed_out{};

    static auto open(id<MTLDevice> device) -> std::expected<std::shared_ptr<Command_slot>, Failure>;

    auto learn(double elapsed) const -> void;

    auto retain(id<MTLAllocation> allocation) -> void;
    auto retain(const Storage& storage) -> void;

    auto retire() -> void;
    auto clear() -> void;

    auto store(std::span<const std::byte> bytes) -> std::expected<MTLGPUAddress, Failure>;

    auto order(std::span<const Storage> accesses) -> void;

    auto dispatch(const Pass& pass, const Pipeline& pipeline, std::span<const Storage> accesses, simd_ulong3 group, simd_ulong3 origin, simd_ulong3 extent) -> std::expected<void, Failure>;
};

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PACING]

auto clamp_pace_value(float value, float least, float most) -> float { return std::fmin(std::fmax(value, least), most); }

auto normalized_pace(scheduling_pace pace) -> scheduling_pace {
    const auto chosen = [&](float scheduling_pace::* field) {
        const auto value = pace.*field > 0.0F ? pace.*field : scheduling_pace_shared.*field;
        return clamp_pace_value(value, scheduling_pace_least.*field, scheduling_pace_most.*field);
    };
    return {.command = chosen(&scheduling_pace::command), .share = chosen(&scheduling_pace::share), .timeout = chosen(&scheduling_pace::timeout)};
}

auto deadline_after(double seconds) -> dispatch_time_t { return dispatch_time(DISPATCH_TIME_NOW, static_cast<std::int64_t>(seconds * static_cast<double>(NSEC_PER_SEC))); }

auto steady_duration(double seconds) -> std::chrono::steady_clock::duration { return std::chrono::duration_cast<std::chrono::steady_clock::duration>(std::chrono::duration<double>{seconds}); }

// --- [QUEUE_CLOCK]

auto clock_of(id<MTL4CommandQueue> queue) -> NSMutableData* {
    const void* const key = sel_registerName(SCHEDULING_CLOCK);
    const auto version = [](NSMutableData* record) static { return static_cast<const scheduling_clock*>(record.bytes)->version; };
    const auto fresh = [] static {
        constexpr scheduling_clock started{.version = clock_version, .reserved = 0U, .completed = 0, .resume = 0};
        return [NSMutableData dataWithBytes:&started length:sizeof started];
    };
    const auto attached = [&] {
        NSMutableData* const made = fresh();
        objc_setAssociatedObject(queue, key, made, OBJC_ASSOCIATION_RETAIN);
        return made;
    };
    @synchronized(queue) {
        NSMutableData* const held = objc_getAssociatedObject(queue, key);
        return held == nil ? attached() : version(held) == clock_version ? held : fresh();
    }
}

auto clock_field(NSMutableData* record, std::int64_t scheduling_clock::* field) -> std::atomic_ref<std::int64_t> {
    return std::atomic_ref<std::int64_t>{static_cast<scheduling_clock*>(record.mutableBytes)->*field};
}

auto clock_time(NSMutableData* record, std::int64_t scheduling_clock::* field) -> std::chrono::steady_clock::time_point {
    return std::chrono::steady_clock::time_point{std::chrono::nanoseconds{clock_field(record, field).load(std::memory_order_acquire)}};
}

auto advance_clock(NSMutableData* record, std::int64_t scheduling_clock::* field, std::chrono::steady_clock::time_point time) -> void {
    const auto stored = clock_field(record, field);
    const auto wanted = std::chrono::duration_cast<std::chrono::nanoseconds>(time.time_since_epoch()).count();
    data::outcomes::iterate(stored.load(std::memory_order_acquire), [&](std::int64_t prior) {
        auto seen = prior;
        return prior >= wanted || stored.compare_exchange_weak(seen, wanted, std::memory_order_acq_rel) ? std::nullopt : std::optional{seen};
    });
}

// --- [MEMORY]

auto storage_of(id<MTLAllocation> resource, bool written = false, std::size_t step = 0U) -> Storage {
    const auto root = data::outcomes::iterate(resource, [](id<MTLAllocation> held) static -> std::optional<id<MTLAllocation>> {
        const id<MTLTexture> texture = [held respondsToSelector:@selector(parentTexture)] ? static_cast<id<MTLTexture>>(held) : nil;
        const id<MTLResource> parent = texture.parentTexture;
        const id<MTLResource> backing = parent != nil ? parent : texture.buffer;
        return backing != nil ? std::optional<id<MTLAllocation>>{backing} : std::nullopt;
    });
    const id<MTLResource> placed = [root respondsToSelector:@selector(heap)] ? static_cast<id<MTLResource>>(root) : nil;
    const id<MTLHeap> heap = placed.heap;
    const id<MTLBuffer> buffer = [root conformsToProtocol:@protocol(MTLBuffer)] ? static_cast<id<MTLBuffer>>(root) : nil;
    const id<MTLTexture> texture = [root respondsToSelector:@selector(iosurface)] ? static_cast<id<MTLTexture>>(root) : nil;
    const auto surface = (__bridge IOSurface*)texture.iosurface;
    return Storage{
        .resource = resource,
        .allocation = heap != nil ? static_cast<id<MTLAllocation>>(heap) : root,
        .root = root,
        .placement = heap != nil && heap.type == MTLHeapTypePlacement ? NSMakeRange(placed.heapOffset, placed.allocatedSize) : NSRange{},
        .mapped = buffer != nil && buffer.storageMode == MTLStorageModeShared ? NSMakeRange(std::bit_cast<std::uintptr_t>(buffer.contents), buffer.length) : NSRange{},
        .surface = surface.surfaceID,
        .written = written,
        .step = step
    };
}

auto History::follow(std::span<const Storage> accesses) -> Conflict {
    const auto strongest = [&](const Storage& later) {
        return std::ranges::fold_left(touched | std::views::transform([&](const Storage& prior) { return prior.conflict(later); }), Conflict::none, std::ranges::max);
    };
    const auto conflict = std::ranges::fold_left(accesses | std::views::transform(strongest), Conflict::none, std::ranges::max);
    std::erase_if(touched, [&](const Storage& prior) { return conflict == Conflict::aliased || (conflict == Conflict::shared && !prior.written); });
    std::ranges::for_each(touched, [&](Storage& prior) { prior.ordered = prior.ordered || conflict == Conflict::shared; });
    std::ranges::for_each(accesses, [&](const Storage& access) {
        std::erase_if(touched, [&](const Storage& prior) { return prior.ordered && access.written && prior.root == access.root; });
        const bool known = std::ranges::any_of(touched, [&](const Storage& prior) { return !prior.ordered && prior.root == access.root && (prior.written || !access.written); });
        touched.insert(touched.end(), known ? 0U : 1U, access);
    });
    return conflict;
}

}

auto aliases(id<MTLAllocation> _Nullable first, id<MTLAllocation> _Nullable second) -> bool {
    const auto left = filled(first);
    const auto right = filled(second);
    return left && right && storage_of(*left).overlaps(storage_of(*right));
}

namespace {

// --- [GRIDS]

auto grid_dimensions(MTLSize size) -> simd_ulong3 { return {size.width, size.height, size.depth}; }

auto nonempty(const Pass& pass) -> bool { return pass.counted || simd_all(grid_dimensions(pass.grid) > 0U); }

auto extent_of(const Pass& pass) -> simd_ulong3 {
    const auto stated = grid_dimensions(pass.grid);
    return pass.counted ? simd_max(stated, simd_ulong3{1U, 1U, 1U}) : stated;
}

auto metal_size(simd_ulong3 sides) -> MTLSize { return MTLSizeMake(sides.x, sides.y, sides.z); }

auto dispatch_threads(id<MTLComputePipelineState> state, simd_ulong3 group, simd_ulong3 extent) -> simd_ulong3 {
    return simd_all(grid_dimensions(state.requiredThreadsPerThreadgroup) > 0U) ? (extent + group - 1U) / group * group : extent;
}

auto dispatch_work(id<MTLComputePipelineState> state, simd_ulong3 group, simd_ulong3 extent, double weight) -> double {
    const auto threads = dispatch_threads(state, group, extent);
    const auto width = state.threadExecutionWidth;
    const auto lanes = [&](this const auto& self, std::size_t axis, std::size_t occupied) -> double {
        const auto groups = [&] {
            const auto full = threads[axis] / group[axis];
            const auto tail = threads[axis] % group[axis];
            return static_cast<double>(full) * self(axis + 1U, occupied * group[axis]) + (tail == 0U ? 0.0 : self(axis + 1U, occupied * tail));
        };
        return axis == 3U ? static_cast<double>(aligned(occupied, width)) : groups();
    };
    return (weight > 0.0 ? weight : 1.0) * lanes(0U, 1U);
}

auto format_dimensions(simd_ulong3 sides) -> std::string {
    const std::array<std::size_t, 3> each_side{sides.x, sides.y, sides.z};
    return std::format("{} by {} by {}", each_side[0], each_side[1], each_side[2]);
}

auto strided(const Pass& pass) -> bool {
    return std::ranges::any_of(pass.arguments, [](const Argument& argument) static {
        const auto* const range = std::get_if<Range>(&argument.value);
        return range != nullptr && range->stride > 0U;
    });
}

auto divisible_axes(const Pass& pass, const Pipeline& pipeline) -> unsigned {
    const auto stated = pass.partition.visit<unsigned>(Overloaded{[](Axes tiles) static { return unsigned{std::to_underlying(tiles)}; }, [](Collective) static { return 0U; }});
    const auto reachable = strided(pass) ? unsigned{std::to_underlying(Axes::x)} : pipeline.uses_buffer(grid_origin_slot) ? unsigned{std::to_underlying(Axes::xyz)} : 0U;
    return pass.counted ? 0U : stated & reachable;
}

auto group_memory(const Pass& pass) -> std::vector<Group_memory> {
    auto wanted = pass.memory;
    wanted.insert(wanted.end(), pass.scratch > 0U ? 1U : 0U, Group_memory{.slot = 0U, .bytes = pass.scratch});
    return wanted
           | std::views::transform([](const Group_memory& memory) static { return Group_memory{.slot = memory.slot, .bytes = aligned(memory.bytes, constant_alignment)}; })
           | std::ranges::to<std::vector>();
}

auto threadgroup_size(const Pass& pass, const Pipeline& pipeline) -> std::expected<simd_ulong3, Failure> {
    constexpr auto square = 8UZ;
    constexpr auto cube = 4UZ;
    const id<MTLComputePipelineState> state = pipeline.state();
    const auto most = state.maxTotalThreadsPerThreadgroup;
    const auto lanes = state.threadExecutionWidth;
    const auto stated = grid_dimensions(state.requiredThreadsPerThreadgroup);
    const bool fixed = simd_all(stated > 0U);
    const simd_ulong3 solid{square, std::clamp(most / square, 1UZ, square), std::clamp(most / (square * square), 1UZ, cube)};
    const simd_ulong3 flat{lanes, pass.grid.height > 1U ? std::clamp(most / lanes, 1UZ, square) : 1U, 1U};
    const auto natural = pass.grid.depth > 1U ? solid : flat;
    const auto wanted = pass.group.transform(grid_dimensions).value_or(fixed ? stated : natural);
    const bool allowed =
        simd_all(wanted > 0U) && simd_all(wanted <= grid_dimensions(state.device.maxThreadsPerThreadgroup)) && wanted.x <= most / wanted.y / wanted.z && (!fixed || simd_equal(wanted, stated));
    const auto extent = extent_of(pass);
    const auto origin = grid_dimensions(pass.origin);
    const auto biggest = std::numeric_limits<std::uint32_t>::max();
    const bool fits = simd_all(extent <= biggest) && simd_all(origin <= biggest) && simd_all(extent - 1U <= biggest - origin);
    const bool slots = pass.textures.size() <= texture_slots && std::ranges::all_of(pass.arguments, [](const Argument& argument) static { return argument.slot < grid_origin_slot; });
    const bool complete = pass.partition.visit<bool>(Overloaded{[](Axes) static { return true; }, [&](Collective) { return pass.counted || (allowed && simd_all(extent % wanted == 0U)); }});
    const auto memory = state.device.maxThreadgroupMemoryLength;
    const auto statically_used = state.staticThreadgroupMemoryLength;
    const auto lengths = group_memory(pass);
    const auto needed =
        std::ranges::fold_left(lengths | std::views::transform(&Group_memory::bytes), 0UZ, [](std::size_t held, std::size_t length) static { return std::saturating_add(held, length); });
    const bool scratch = (!pipeline.needs_scratch() || needed > 0U) && needed <= memory - std::min(memory, statically_used);
    return valid({{.holds = fits, .reason = "exceeds the kernel's coordinate range"},
                     {.holds = slots, .reason = "exceeds the argument slots available to the kernel"},
                     {.holds = complete, .reason = "requires complete groups"},
                     {.holds = strided(pass) || pipeline.uses_buffer(grid_origin_slot) || simd_all(origin == 0U), .reason = "has no grid origin binding"},
                     {.holds = scratch, .reason = "requires threadgroup memory within what the device offers"},
                     {.holds = allowed, .reason = "requests a group outside the pipeline's dimensions"},
                     {.holds = allowed && pass.weight >= 0.0 && std::isfinite(dispatch_work(state, wanted, extent, pass.weight)), .reason = "requires a finite nonnegative workload"}})
        .transform_error(
            [&](const Failure& cause) { return Failure{.cause = cause.cause, .message = std::format("'{}' in groups of {} {}", pass.kernel.name, format_dimensions(wanted), cause.message)}; })
        .transform([&] { return wanted; });
}

// --- [ARGUMENT_BINDINGS]

auto accesses_of(const Pass& pass, const Pipeline& pipeline) -> std::vector<Access> {
    std::vector<Access> accesses{};
    const auto touch = [&](id<MTLAllocation> _Nullable resource, bool written) {
        std::ranges::for_each(filled(resource), [&](id<MTLAllocation> used) { accesses.push_back({.resource = used, .written = written}); });
    };
    std::ranges::for_each(std::views::indices(pass.textures.size()), [&](std::size_t slot) { touch(pass.textures[slot], pipeline.writes_texture(slot)); });
    std::ranges::for_each(pass.arguments, [&](const Argument& argument) {
        argument.value.visit(Overloaded{
            [&](const Range& range) { touch(range.buffer, pipeline.writes_buffer(argument.slot)); },
            [](const std::vector<std::byte>&) static {},
            [&](id<MTLAccelerationStructure> acceleration) { touch(acceleration, false); }
        });
    });
    std::ranges::for_each(pass.reached, [&](id<MTLAllocation> resource) { touch(resource, false); });
    std::ranges::for_each(pass.written, [&](id<MTLAllocation> resource) { touch(resource, true); });
    std::ranges::for_each(pass.counted, [&](const Counted_grid& counted) { touch(counted.arguments.buffer, false); });
    return accesses;
}

auto storages(std::span<const Access> accesses, std::size_t step) -> std::vector<Storage> {
    return accesses | std::views::transform([step](const Access& access) { return storage_of(access.resource, access.written, step); }) | std::ranges::to<std::vector>();
}

auto bind_arguments(const Pass& pass, const Pipeline& pipeline, simd_ulong3 origin, simd_ulong3 extent, auto image, auto memory, auto constants, auto structure) -> std::expected<void, Failure> {
    const auto absent_texture = [&](std::size_t slot) { return pipeline.uses_texture(slot); };
    const auto absent_buffer = [&](std::size_t slot) { return slot != grid_origin_slot && pipeline.uses_buffer(slot) && !std::ranges::contains(pass.arguments, slot, &Argument::slot); };
    std::ranges::for_each(std::views::iota(pass.textures.size(), texture_slots) | std::views::filter(absent_texture), [&](std::size_t slot) { image(slot, nil); });
    std::ranges::for_each(std::views::indices(pass.textures.size()), [&](std::size_t slot) { image(slot, pass.textures[slot]); });
    std::ranges::for_each(std::views::indices(buffer_slots) | std::views::filter(absent_buffer), [&](std::size_t slot) { memory(slot, nil, 0U); });
    return data::outcomes::each(pass.arguments, [&](const Argument& argument) {
        const auto slot = argument.slot;
        return argument.value.visit<std::expected<void, Failure>>(Overloaded{
            [&](const Range& range) -> std::expected<void, Failure> {
                const auto length = range.buffer.length;
                const bool fits = range.offset < length && (range.stride == 0U || origin.x + extent.x <= (length - range.offset) / range.stride);
                return valid({{.holds = fits, .reason = "the requested range falls outside the bound Metal buffer"}}).transform([&] {
                    memory(slot, range.buffer, range.offset + range.stride * origin.x);
                });
            },
            [&](const std::vector<std::byte>& inlined) { return constants(slot, inlined); },
            [&](id<MTLAccelerationStructure> acceleration) { return structure(slot, acceleration); }
        });
    });
}

}

// --- [REQUIREMENTS] --------------------------------------------------------------------

auto Demand::fits(scheduling_pace pace) const -> bool { return seconds <= std::fmax(static_cast<double>(normalized_pace(pace).command), indivisible); }

auto demand(Pipelines& pipelines, std::span<const Pass> passes) -> std::expected<Demand, Failure> {
    auto wanted = passes | std::views::filter(nonempty);

    struct Total {
        Demand demand{};
        Residents together{};
    };

    const auto count = [&] {
        return data::outcomes::fold(wanted, Total{}, [&](Total held, const Pass& pass) {
            const auto& pipeline = *pipelines.known(pass.kernel);
            return threadgroup_size(pass, pipeline).transform([&](simd_ulong3 group) {
                Residents own{};
                std::ranges::for_each(storages(accesses_of(pass, pipeline), 0U), [&](const Storage& storage) {
                    own.add(storage);
                    held.together.add(storage);
                });
                const auto cost = pipeline.timing(pass.workload)->read();
                const auto extent = extent_of(pass);
                const auto least = divisible_axes(pass, pipeline) == 0U ? extent : simd_min(extent, group);
                const auto estimate = [&](simd_ulong3 part) { return cost.known() ? cost.estimate(dispatch_work(pipeline.state(), group, part, pass.weight)) : 0.0; };
                held.demand = {
                    .seconds = held.demand.seconds + estimate(extent),
                    .indivisible = std::fmax(held.demand.indivisible, estimate(least)),
                    .unmeasured = held.demand.unmeasured + (cost.known() ? 0U : 1U),
                    .together = held.together.bytes,
                    .largest = std::max(held.demand.largest, own.bytes)
                };
                return std::move(held);
            });
        }).transform([](const Total& total) static { return total.demand; });
    };
    return pipelines.prepare(wanted | std::views::transform(&Pass::kernel) | std::ranges::to<std::vector>()).and_then(count);
}

auto load(Pipelines& pipelines, std::span<const Pass> passes, scheduling_pace pace) -> double {
    const auto share = [&](const Demand& needed) {
        const auto budget = std::fmax(static_cast<double>(normalized_pace(pace).command), needed.indivisible);
        return needed.unmeasured > 0U ? std::numeric_limits<double>::infinity() : needed.seconds / budget;
    };
    return demand(pipelines, passes).transform(share).value_or(std::numeric_limits<double>::infinity());
}

// --- [LENT_ENCODERS] -------------------------------------------------------------------

auto encoded(Pipelines& pipelines, std::span<const Pass> passes, id<MTLComputeCommandEncoder> encoder, NSMutableSet<id<MTLAllocation>>* _Nullable retained) -> std::expected<void, Failure> {
    auto wanted = passes | std::views::filter(nonempty);
    History history{};
    const auto use = [&](id<MTLAllocation> allocation, MTLResourceUsage usage) {
        [allocation conformsToProtocol:@protocol(MTLHeap)] ? [encoder useHeap:static_cast<id<MTLHeap>>(allocation)] : [encoder useResource:static_cast<id<MTLResource>>(allocation) usage:usage];
    };
    const auto dispatched = [&](std::size_t step, const Pass& pass, const Pipeline& pipeline, simd_ulong3 group) {
        const id<MTLComputePipelineState> state = pipeline.state();
        const auto origin = grid_dimensions(pass.origin);
        const auto position = simd_uint(origin);
        const auto accesses = storages(accesses_of(pass, pipeline), step + 1U);
        const bool dependent = history.follow(accesses) != Conflict::none;
        std::ranges::for_each(std::views::indices(step == 0U || dependent ? 1UZ : 0UZ), [&](std::size_t) { [encoder memoryBarrierWithScope:MTLBarrierScopeBuffers | MTLBarrierScopeTextures]; });
        [retained addObject:state];
        std::ranges::for_each(accesses, [&](const Storage& storage) { [retained addObject:storage.resource]; });
        [encoder setComputePipelineState:state];
        [encoder setBytes:&position length:sizeof position atIndex:grid_origin_slot];
        std::ranges::for_each(pass.reached, [&](id<MTLAllocation> allocation) { use(allocation, MTLResourceUsageRead); });
        std::ranges::for_each(pass.written, [&](id<MTLAllocation> allocation) { use(allocation, MTLResourceUsageRead | MTLResourceUsageWrite); });
        const auto launch = [&] {
            const auto size = metal_size(group);
            std::ranges::for_each(group_memory(pass), [&](const Group_memory& memory) { [encoder setThreadgroupMemoryLength:memory.bytes atIndex:memory.slot]; });
            pass.counted ? [encoder dispatchThreadgroupsWithIndirectBuffer:pass.counted->arguments.buffer indirectBufferOffset:pass.counted->arguments.offset threadsPerThreadgroup:size]
                         : [encoder dispatchThreads:metal_size(dispatch_threads(state, group, extent_of(pass))) threadsPerThreadgroup:size];
        };
        return bind_arguments(
            pass,
            pipeline,
            origin,
            extent_of(pass),
            [&](std::size_t slot, id<MTLTexture> _Nullable texture) { [encoder setTexture:texture atIndex:slot]; },
            [&](std::size_t slot, id<MTLBuffer> _Nullable resource, std::size_t offset) { [encoder setBuffer:resource offset:offset atIndex:slot]; },
            [&](std::size_t slot, std::span<const std::byte> inlined) {
                const auto copied = [&] -> std::expected<void, Failure> {
                    [encoder setBytes:inlined.data() length:inlined.size() atIndex:slot];
                    return {};
                };
                return !inlined.empty() && inlined.size() < inline_limit ? copied() : buffer(encoder.device, inlined).transform([&](id<MTLBuffer> held) {
                    [retained addObject:held];
                    [encoder setBuffer:held offset:0U atIndex:slot];
                });
            },
            [&](std::size_t slot, id<MTLAccelerationStructure> structure) -> std::expected<void, Failure> {
                [encoder setAccelerationStructure:structure atBufferIndex:slot];
                return {};
            })
            .transform(launch);
    };
    const auto countable = [](const Pass& pass) static { return !pass.counted || pass.counted->groups; };
    return valid({{.holds = std::ranges::all_of(wanted, countable), .reason = "a Metal 3 encoder reads a count of groups from a buffer, never one of threads"}})
        .and_then([&] { return pipelines.prepare(wanted | std::views::transform(&Pass::kernel) | std::ranges::to<std::vector>()); })
        .and_then([&] {
            return data::outcomes::each(std::views::enumerate(wanted), [&](const auto& entry) {
                const auto& [step, pass] = entry;
                const auto& pipeline = *pipelines.known(pass.kernel);
                return threadgroup_size(pass, pipeline).and_then([&](simd_ulong3 group) { return dispatched(static_cast<std::size_t>(step), pass, pipeline, group); });
            });
        });
}

// --- [COMMAND_SLOTS] -------------------------------------------------------------------

auto Command_slot::open(id<MTLDevice> device) -> std::expected<std::shared_ptr<Command_slot>, Failure> {
    MTL4ArgumentTableDescriptor* const slots = [MTL4ArgumentTableDescriptor new];
    slots.maxBufferBindCount = buffer_slots;
    slots.maxTextureBindCount = texture_slots;
    slots.initializeBindings = YES;
    NSError* error = nil;
    const id<MTLResidencySet> resident = [device newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:&error];
    const id<MTL4ArgumentTable> table = [device newArgumentTableWithDescriptor:slots error:&error];
    const id<MTLBuffer> constants = [device newBufferWithLength:constant_bytes options:MTLResourceStorageModeShared];
    const bool whole = resident != nil && table != nil && constants != nil;
    return whole ? std::expected<std::shared_ptr<Command_slot>, Failure>{std::make_shared<Command_slot>(Command_slot{.resident = resident, .table = table, .constants = constants})}
                 : failure(error, "command memory ran out", Cause::out_of_memory);
}

auto Command_slot::learn(double elapsed) const -> void {
    std::ranges::for_each(workloads, [&](const auto& entry) {
        const auto& [timing, workload] = entry;
        const bool alone = workloads.size() == 1U && workload.dispatches == 1U;
        const auto change = std::pow(elapsed / predicted_duration, workload.predicted / predicted_duration);
        timing->update([&](const Cost& prior) { return alone ? prior.observed(workload.work, elapsed) : prior.scaled(change, workload.largest); });
    });
}

auto Command_slot::retain(id<MTLAllocation> allocation) -> void {
    [resident addAllocation:allocation];
    [resources addObject:allocation];
}

auto Command_slot::retain(const Storage& storage) -> void {
    [resident addAllocation:storage.allocation];
    [resources addObject:storage.resource];
    own.add(storage);
    in_flight.add(storage);
}

auto Command_slot::retire() -> void {
    encoder = nil;
    [resident removeAllAllocations];
    [resident commit];
    [resources removeAllObjects];
    encodings.clear();
    history = {};
    backing = nil;
    queue = nil;
}

auto Command_slot::clear() -> void {
    workloads.clear();
    predicted_duration = 0.0;
    own = {};
    in_flight = {};
    completion_result.reset();
    error = nil;
    seconds.reset();
    commit_result = {};
    timed_out = false;
}

auto Command_slot::store(std::span<const std::byte> bytes) -> std::expected<MTLGPUAddress, Failure> {
    const auto length = aligned(bytes.size(), constant_alignment);
    const auto separate = [&] {
        return buffer(constants.device, bytes).transform([&](id<MTLBuffer> made) {
            retain(made);
            return made.gpuAddress;
        });
    };
    const auto grown = [&] {
        return buffer(constants.device, constant_bytes, MTLResourceStorageModeShared).transform([&](id<MTLBuffer> made) {
            retain(made);
            constants = made;
            constant_offset = 0U;
        });
    };
    const auto stored_bytes = [&] {
        const auto start = std::exchange(constant_offset, constant_offset + length);
#pragma clang unsafe_buffer_usage begin
        std::ranges::copy(bytes, static_cast<std::byte*>(constants.contents) + start);
#pragma clang unsafe_buffer_usage end
        return constants.gpuAddress + start;
    };
    const auto packed = [&] { return (length <= constants.length - constant_offset ? std::expected<void, Failure>{} : grown()).transform(stored_bytes); };
    return length > constant_bytes ? separate() : packed();
}

auto Command_slot::order(std::span<const Storage> accesses) -> void {
    const auto conflict = history.follow(accesses);
    const auto visible = conflict == Conflict::aliased ? every_write : MTL4VisibilityOptions{MTL4VisibilityOptionDevice};
    std::ranges::for_each(
        std::views::indices(conflict == Conflict::none ? 0UZ : 1UZ), [&](std::size_t) { [encoder barrierAfterEncoderStages:work_stages beforeEncoderStages:work_stages visibilityOptions:visible]; });
    std::ranges::for_each(accesses, [&](const Storage& storage) { retain(storage); });
}

auto Command_slot::dispatch(const Pass& pass, const Pipeline& pipeline, std::span<const Storage> accesses, simd_ulong3 group, simd_ulong3 origin, simd_ulong3 extent) -> std::expected<void, Failure> {
    const auto launch = [&](const Counted_grid& counted) {
        const auto address = counted.arguments.buffer.gpuAddress + counted.arguments.offset;
        counted.groups ? [encoder dispatchThreadgroupsWithIndirectBuffer:address threadsPerThreadgroup:metal_size(group)] : [encoder dispatchThreadsWithIndirectBuffer:address];
    };
    return bind_arguments(
        pass,
        pipeline,
        origin,
        extent,
        [&](std::size_t slot, id<MTLTexture> _Nullable texture) { [table setTexture:(texture != nil ? texture.gpuResourceID : MTLResourceID{}) atIndex:slot]; },
        [&](std::size_t slot, id<MTLBuffer> _Nullable resource, std::size_t offset) { [table setAddress:resource.gpuAddress + offset atIndex:slot]; },
        [&](std::size_t slot, std::span<const std::byte> inlined) { return store(inlined).transform([&](MTLGPUAddress place) { [table setAddress:place atIndex:slot]; }); },
        [&](std::size_t slot, id<MTLAccelerationStructure> structure) -> std::expected<void, Failure> {
            [table setResource:structure.gpuResourceID atBufferIndex:slot];
            return {};
        })
        .and_then([&] { return store(bytes(simd_uint(origin))); })
        .transform([&](MTLGPUAddress place) {
            [table setAddress:place atIndex:grid_origin_slot];
            order(accesses);
            retain(pipeline.state());
            [encoder setArgumentTable:table];
            [encoder setComputePipelineState:pipeline.state()];
            std::ranges::for_each(group_memory(pass), [&](const Group_memory& memory) { [encoder setThreadgroupMemoryLength:memory.bytes atIndex:memory.slot]; });
            pass.counted ? launch(*pass.counted) : [encoder dispatchThreads:metal_size(dispatch_threads(pipeline.state(), group, extent)) threadsPerThreadgroup:metal_size(group)];
        });
}

// --- [MACHINE] -------------------------------------------------------------------------

auto Machine::open(std::unique_ptr<Pipelines> pipelines) -> std::expected<std::unique_ptr<Machine>, Failure> {
    const auto device = pipelines->device();
    std::unique_ptr<Machine> made{new Machine{std::move(pipelines)}};
    return data::outcomes::each(made->command_slots_, [&](std::shared_ptr<Command_slot>& place) {
        return Command_slot::open(device).and_then([&](const std::shared_ptr<Command_slot>& slot) -> std::expected<void, Failure> {
            slot->allocator = [device newCommandAllocator];
            slot->commands = [device newCommandBuffer];
            place = slot;
            return slot->allocator != nil && slot->commands != nil ? std::expected<void, Failure>{} : failure(Cause::out_of_memory, "command memory ran out");
        });
    }).transform([&] { return std::move(made); });
}

auto Machine::usage() const -> scheduling_usage {
    const std::unique_lock counting{state_mutex_};
    return usage_;
}

// --- [SCHEDULES] -----------------------------------------------------------------------

struct Schedule::Step {
    std::vector<Storage> accesses;
    std::shared_ptr<Timing> timing;
};

struct Schedule::Transfer {
    Step step;
    std::size_t bytes;
    std::size_t units;
    std::function<void(id<MTL4ComputeCommandEncoder>, NSRange)> encode;
};

Schedule::Schedule(Machine& machine, id<MTL4CommandQueue> queue, scheduling_pace pace, id _Nullable backing, Timeline timeline, std::optional<std::uint64_t> memory)
    : machine_{machine},
      queue_{queue},
      clock_{clock_of(queue)},
      backing_{backing},
      timeline_{timeline},
      pace_{normalized_pace(pace)},
      memory_{memory.value_or(machine.device().recommendedMaxWorkingSetSize)} {}

Schedule::~Schedule() { abandon(); }

auto Schedule::Release::operator()(Machine* const machine) const noexcept -> void {
    {
        const std::unique_lock held{machine->state_mutex_};
        machine->owner_ = {};
        ++machine->turns_;
    }
    machine->available_.notify_all();
}

auto Schedule::abandon() -> void {
    std::ranges::for_each(data::outcomes::borrowed(std::to_address(frame_)), [](Command_slot& frame) static {
        [frame.encoder endEncoding];
        [frame.commands endCommandBuffer];
        frame.retire();
        frame.clear();
    });
    frame_.reset();
}

auto Schedule::step(std::span<const Access> accesses, std::shared_ptr<Timing> timing) -> Step { return {.accesses = storages(accesses, ++steps_), .timing = std::move(timing)}; }

// --- [PASSES]

auto Schedule::run(const Pass& pass) -> std::expected<void, Failure> { return run(std::span{&pass, 1UZ}); }

auto Schedule::run(std::span<const Pass> passes) -> std::expected<void, Failure> {
    return record([&] {
        auto& pipelines = machine_.pipelines();
        const auto wanted = passes | std::views::filter(nonempty) | std::views::transform([](const Pass& pass) static { return std::cref(pass); }) | std::ranges::to<std::vector>();
        const bool ready = std::ranges::all_of(wanted, [&](const Pass& pass) { return pipelines.known(pass.kernel).has_value(); });
        const auto prepared = [&] {
            const auto kernels = wanted | std::views::transform([](const Pass& pass) static { return pass.kernel; }) | std::ranges::to<std::vector>();
            return submit().and_then([&] { return pipelines.prepare(kernels, timeline_.cancelled); });
        };
        const auto encode = [&](const Pass& pass) {
            const auto& pipeline = *pipelines.known(pass.kernel);
            return threadgroup_size(pass, pipeline).and_then([&](simd_ulong3 group) {
                return encode_partition(step(accesses_of(pass, pipeline), pipeline.timing(pass.workload)), pass, pipeline, group, grid_dimensions(pass.origin), extent_of(pass));
            });
        };
        const auto report = [&](std::ptrdiff_t index) {
            const auto done = static_cast<double>(index + 1) / static_cast<double>(wanted.size());
            std::ranges::for_each(data::outcomes::borrowed(timeline_.share), [&](double& share) { std::atomic_ref<double>{share}.store(done, std::memory_order_relaxed); });
        };
        return (ready ? std::expected<void, Failure>{} : prepared()).and_then([&] {
            return data::outcomes::each(std::views::enumerate(wanted), [&](const auto& entry) {
                const auto& [index, pass] = entry;
                return encode(pass).transform([&] { report(index); });
            });
        });
    });
}

auto Schedule::encode_partition(const Step& step, const Pass& pass, const Pipeline& pipeline, simd_ulong3 group, simd_ulong3 origin, simd_ulong3 extent) -> std::expected<void, Failure> {
    const auto work = dispatch_work(pipeline.state(), group, extent, pass.weight);
    const auto axes = divisible_axes(pass, pipeline);
    const auto permitted = [&](std::size_t side) { return ((axes >> side) & 1U) != 0U; };
    const bool chosen = pass.group || pipeline.needs_scratch() || simd_all(grid_dimensions(pipeline.state().requiredThreadsPerThreadgroup) > 0U);
    const bool multiple = std::ranges::any_of(std::views::indices(3UZ), [&](std::size_t side) { return permitted(side) && extent[side] > group[side]; });
    const auto grain = chosen || multiple || !step.timing->read().known() ? group : simd_ulong3{pipeline.state().threadExecutionWidth, 1U, 1U};
    const simd_ulong3 cuts = (extent - 1U) / grain;
    const auto cut_count = [&](std::size_t side) { return permitted(side) ? cuts[side] : 0U; };
    const auto axis = std::ranges::max(std::views::indices(3UZ), {}, cut_count);
    const auto split = [&] {
        simd_ulong3 first{};
        first[axis] = (cuts[axis] + 1U) / 2U * grain[axis];
        auto near = extent;
        near[axis] = first[axis];
        return encode_partition(step, pass, pipeline, group, origin, near).and_then([&] { return encode_partition(step, pass, pipeline, group, origin + first, extent - first); });
    };
    const auto encode = [&] { return frame_->dispatch(pass, pipeline, step.accesses, group, origin, extent); };
    return cut_count(axis) > 0U ? encode_within_budget(step, work, encode, std::cref(split)) : encode_within_budget(step, work, encode);
}

// --- [TRANSFERS]

auto Schedule::encode_transfer(const Transfer& transfer, NSRange part) -> std::expected<void, Failure> {
    const auto work = static_cast<double>(transfer.bytes) * static_cast<double>(part.length) / static_cast<double>(transfer.units);
    const auto split = [&] {
        const auto near = part.length / 2U;
        return encode_transfer(transfer, NSMakeRange(part.location, near)).and_then([&] { return encode_transfer(transfer, NSMakeRange(part.location + near, part.length - near)); });
    };
    const auto encode = [&] -> std::expected<void, Failure> {
        frame_->order(transfer.step.accesses);
        transfer.encode(frame_->encoder, part);
        return {};
    };
    return part.length > 1U ? encode_within_budget(transfer.step, work, encode, std::cref(split)) : encode_within_budget(transfer.step, work, encode);
}

auto Schedule::fill(Range range, std::uint8_t value) -> std::expected<void, Failure> {
    const auto end = range.buffer.length;
    const auto length = end - std::min<std::size_t>(range.offset, end);
    const auto encode = [=](id<MTL4ComputeCommandEncoder> encoder, NSRange part) {
        const auto start = range.offset + part.location * fill_unit;
        [encoder fillBuffer:range.buffer range:NSMakeRange(start, std::min(part.length * fill_unit, end - start)) value:value];
    };
    const auto recorded = [&] {
        const auto units = (length - 1U) / fill_unit + 1U;
        const std::array touched{Access{.resource = range.buffer, .written = true}};
        return encode_transfer({.step = step(touched, machine_.transfer_cost_), .bytes = length, .units = units, .encode = encode}, NSMakeRange(0U, units));
    };
    return length == 0U ? std::expected<void, Failure>{} : record(recorded);
}

auto Schedule::copy(id<MTLTexture> from, id<MTLTexture> into) -> std::expected<void, Failure> {
    const bool solid = into.textureType == MTLTextureType3D;
    const bool flat = into.textureType == MTLTextureType2D || into.textureType == MTLTextureType2DArray;
    const bool divisible = (solid || flat) && from.textureType == into.textureType && from.mipmapLevelCount == 1U && into.mipmapLevelCount == 1U && from.width == into.width
                           && from.height == into.height && from.depth == into.depth && from.arrayLength == into.arrayLength;
    const auto bands = (into.height - 1U) / copied_rows + 1U;
    const auto units = !divisible ? 1U : solid ? into.depth : into.arrayLength * bands;
    const auto region = [=](id<MTL4ComputeCommandEncoder> encoder, std::size_t slice, MTLOrigin origin, MTLSize size) {
        [encoder copyFromTexture:from sourceSlice:slice sourceLevel:0U sourceOrigin:origin sourceSize:size toTexture:into destinationSlice:slice destinationLevel:0U destinationOrigin:origin];
    };
    const auto band = [=](id<MTL4ComputeCommandEncoder> encoder, std::size_t unit) {
        const auto row = unit % bands * copied_rows;
        region(encoder, unit / bands, MTLOriginMake(0U, row, 0U), MTLSizeMake(into.width, std::min(copied_rows, into.height - row), 1U));
    };
    const auto encode = [=](id<MTL4ComputeCommandEncoder> encoder, NSRange part) {
        const auto bands_of = [&] { std::ranges::for_each(std::views::iota(part.location, NSMaxRange(part)), [&](std::size_t unit) { band(encoder, unit); }); };
        !divisible ? [encoder copyFromTexture:from toTexture:into] : solid ? region(encoder, 0U, MTLOriginMake(0U, 0U, part.location), MTLSizeMake(into.width, into.height, part.length)) : bands_of();
    };
    return record([&] {
        const std::array touched{Access{.resource = from, .written = false}, Access{.resource = into, .written = true}};
        return encode_transfer({.step = step(touched, machine_.transfer_cost_), .bytes = into.allocatedSize, .units = units, .encode = encode}, NSMakeRange(0U, units));
    });
}

// --- [LENT_WORK]

auto Schedule::run(const Command& command) -> std::expected<void, Failure> {
    return record([&] {
        const auto touched = step(command.touched, machine_.transfer_cost_);
        const auto encode = [&] -> std::expected<void, Failure> {
            frame_->order(touched.accesses);
            frame_->encodings.emplace_back(std::bind_front(command.encode, frame_->encoder))();
            return {};
        };
        return command.bytes == 0U ? encode_in_separate_buffer(touched, encode) : encode_within_budget(touched, static_cast<double>(command.bytes), encode);
    });
}

auto Schedule::run(const Framework& framework) -> std::expected<void, Failure> {
    return record([&] {
        const auto touched = step(framework.touched);
        return encode_in_separate_buffer(touched, [&] -> std::expected<void, Failure> {
            const auto fence = filled(framework.fence);
            frame_->order(touched.accesses);
            [frame_->encoder barrierAfterStages:MTLStageAll beforeQueueStages:MTLStageAll visibilityOptions:every_write];
            std::ranges::for_each(fence, [&](id<MTLFence> held) { [frame_->encoder updateFence:held afterEncoderStages:MTLStageAll]; });
            [std::exchange(frame_->encoder, nil) endEncoding];
            frame_->encodings.emplace_back(std::bind_front(framework.encode, frame_->commands))();
            frame_->encoder = [frame_->commands computeCommandEncoder];
            std::ranges::for_each(fence, [&](id<MTLFence> held) { [frame_->encoder waitForFence:held beforeEncoderStages:MTLStageAll]; });
            return frame_->encoder != nil ? std::expected<void, Failure>{} : failure(Cause::out_of_memory, "command memory ran out");
        });
    });
}

auto Schedule::run(const Mapping& mapping) -> std::expected<void, Failure> {
    const auto update = [&] {
        const dispatch_group_t returned = dispatch_group_create();
        const auto outcome = std::make_shared<std::expected<void, Failure>>();
        const id<MTL4CommandQueue> queue = queue_;
        const Mapping stated{mapping};
        dispatch_group_async(returned, machine_.submissions_, ^{
            *outcome = contain([&] -> std::expected<void, Failure> {
                [queue updateTextureMappings:stated.texture heap:stated.heap operations:stated.tiles.data() count:stated.tiles.size()];
                return {};
            });
        });
        const bool answered = dispatch_group_wait(returned, deadline_after(static_cast<double>(pace_.timeout))) == 0;
        return answered ? *outcome : failure(Cause::timed_out, std::format("the queue has not taken a change of sparse tiles after {} s", pace_.timeout));
    };
    return mapping.tiles.empty() ? std::expected<void, Failure>{} : record([&] {
        return submit().and_then([&] { return proceeds(); }).and_then([&] { return claim(false); }).and_then(update).and_then([&] { return release(Machine::max_pending_buffers); });
    });
}

auto Schedule::finish(std::expected<void, Failure> recorded) -> std::expected<void, Failure> {
    return record([&] {
        return std::move(recorded).and_then([&] { return frame_ != nullptr ? submit(true) : claim(true).and_then([&] { return release(0UZ); }); }).transform([&] { machine_.pipelines().save(); });
    });
}

// --- [BUDGET]

auto Schedule::crowded(const Step& step) const -> bool { return frame_->in_flight.with(step.accesses) > memory_; }

auto Schedule::drain() -> std::expected<void, Failure> {
    return settle(0UZ).transform([&] { frame_->in_flight = frame_->own; });
}

auto Schedule::encode_within_budget(const Step& step, double work, std::invocable auto encode, std::function<std::expected<void, Failure>()> split) -> std::expected<void, Failure> {
    return begin().and_then([&] {
        const auto cost = step.timing->read();
        const auto predicted = cost.estimate(work);
        const auto budget = static_cast<double>(pace_.command);
        const bool probing = work > cost.proven;
        const bool full = !frame_->workloads.empty() && (probing || crowded(step) || frame_->predicted_duration + predicted > budget);
        const bool waiting = crowded(step) && machine_.submitted_count_ != machine_.completed_count_;
        const auto again = [&] { return encode_within_budget(step, work, encode, split); };
        const auto account = [&] {
            auto& workload = frame_->workloads[step.timing];
            workload = {.work = work, .predicted = workload.predicted + predicted, .largest = std::fmax(workload.largest, work), .dispatches = workload.dispatches + 1U};
            frame_->predicted_duration += predicted;
            return probing ? submit(true) : std::expected<void, Failure>{};
        };
        return split && !cost.permits(work, budget) ? split() : full ? submit().and_then(again) : waiting ? drain().and_then(again) : encode().and_then(account);
    });
}

auto Schedule::encode_in_separate_buffer(const Step& step, std::invocable auto encode) -> std::expected<void, Failure> {
    const auto alone = [&] { return crowded(step) ? drain() : std::expected<void, Failure>{}; };
    return submit().and_then([&] { return begin(); }).and_then(alone).and_then(encode).and_then([&] { return submit(); });
}

// --- [RECORDING]

auto Schedule::record(std::invocable auto operation) -> std::expected<void, Failure> {
    const auto perform = [&] {
        auto result = contain(operation);
        const auto failed = [&] {
            abandon();
            const bool pending = completion_result_.use_count() > 1 && result.error().cause != Cause::timed_out;
            const auto completion = pending ? claim(true).and_then([&] { return release(0UZ); }) : std::expected<void, Failure>{};
            turn_.reset();
            const bool outstanding = !completion && completion_result_.use_count() > 1;
            return drained(result, outstanding ? failure(Cause::timed_out, completion.error().message) : completion);
        };
        return !result && (turn_ || completion_result_.use_count() > 1) ? failed() : std::move(result);
    };
    return exclusive(recording_, [&] {
        const bool owner = !turn_ || machine_.owner_ == std::this_thread::get_id();
        return owner ? perform() : failure(Cause::invalid, "the open schedule belongs to another thread");
    });
}

// --- [TURNS]

auto Schedule::proceeds() const -> std::expected<void, Failure> { return stopped(timeline_.cancelled) ? failure(Cause::cancelled, "the caller stopped the work") : std::expected<void, Failure>{}; }

auto Schedule::claim(bool draining) -> std::expected<void, Failure> {
    struct Wait {
        std::uint64_t turn;
        std::chrono::steady_clock::time_point deadline;
    };

    const auto acquire = [&] {
        const auto thread = std::this_thread::get_id();
        const auto patience = steady_duration(static_cast<double>(pace_.timeout));
        const auto slice = steady_duration(static_cast<double>(std::fmax(pace_.command, scheduling_pace_frame.command)));
        std::unique_lock held{machine_.state_mutex_};
        const auto wait = [&] {
            const auto place = machine_.line_.try_emplace(machine_.arrivals_++, !draining && pace_.share < scheduling_pace_most.share).first;
            const auto next = [&] {
                const bool rested = timeline_.now() >= clock_time(clock_, &scheduling_clock::resume);
                return std::ranges::find_if(machine_.line_, [&](const auto& waiter) { return rested || !waiter.second; });
            };
            const auto ready = [&] { return machine_.owner_ == std::thread::id{} && next() == place; };
            const auto waited = data::outcomes::iterate(Wait{.turn = machine_.turns_, .deadline = timeline_.now() + patience}, [&](const Wait& prior) -> std::expected<std::optional<Wait>, Failure> {
                const auto resting = clock_time(clock_, &scheduling_clock::resume) - timeline_.now();
                const auto pause = resting > resting.zero() ? std::min(resting, slice) : slice;
                const bool open = ready() || machine_.available_.wait_for(held, pause, ready);
                const bool stuck = machine_.owner_ != std::thread::id{} && machine_.turns_ == prior.turn && timeline_.now() >= prior.deadline;
                const auto following = machine_.turns_ == prior.turn && machine_.owner_ != std::thread::id{} ? prior : Wait{.turn = machine_.turns_, .deadline = timeline_.now() + patience};
                return open                                        ? std::expected<std::optional<Wait>, Failure>{std::nullopt}
                       : !draining && stopped(timeline_.cancelled) ? failure(Cause::cancelled, "the caller stopped the work")
                       : stuck                                     ? failure(Cause::failed, std::format("another schedule of this machine kept its command open for {} s", pace_.timeout))
                                                                   : std::expected<std::optional<Wait>, Failure>{following};
            });
            machine_.line_.erase(place);
            return waited.transform([](const Wait&) static {});
        };
        const bool reentered = dispatch_get_specific(&machine_) != nullptr || machine_.owner_ == thread;
        const auto claimed = (reentered ? failure(Cause::invalid, "a schedule already owns this machine on the calling thread") : wait()).transform([&] {
            machine_.owner_ = thread;
            turn_.reset(&machine_);
        });
        machine_.available_.notify_all();
        return claimed;
    };
    return turn_ ? std::expected<void, Failure>{} : acquire();
}

// --- [SUBMISSION]

auto Schedule::begin() -> std::expected<void, Failure> {
    const auto reset = [&] {
        const auto slots = machine_.command_slots_.size();
        frame_ = machine_.command_slots_[machine_.submitted_count_ % slots];
        frame_->completion_result = completion_result_;
        frame_->pace = pace_;
        frame_->queue = queue_;
        frame_->clock = clock_;
        frame_->backing = backing_;
        frame_->constant_offset = 0U;
        std::ranges::for_each(std::views::iota(machine_.completed_count_, machine_.submitted_count_),
            [&](std::size_t index) { std::ranges::for_each(machine_.command_slots_[index % slots]->own.sizes, [&](const auto& entry) { frame_->in_flight.add(entry.first, entry.second); }); });
        [frame_->allocator reset];
        [frame_->commands beginCommandBufferWithAllocator:frame_->allocator];
        @autoreleasepool {
            frame_->encoder = [frame_->commands computeCommandEncoder];
        }
        [frame_->encoder barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageAll visibilityOptions:every_write];
        frame_->retain(frame_->constants);
        return frame_->encoder != nil ? std::expected<void, Failure>{} : failure(Cause::out_of_memory, "command memory ran out");
    };
    const auto prior = [&] {
        const bool pending = machine_.submitted_count_ != machine_.completed_count_;
        const bool ordered = pending && !machine_.command_slots_[machine_.completed_count_ % machine_.command_slots_.size()]->timed_out && machine_.last_queue_ == queue_;
        return settle(ordered ? Machine::max_pending_buffers : 0UZ);
    };
    return frame_ != nullptr ? *completion_result_ : proceeds().and_then([&] { return claim(false); }).and_then(prior).and_then(reset);
}

auto Schedule::submit(bool settled) -> std::expected<void, Failure> {
    const auto send = [&] {
        const auto frame = frame_;
        const auto now = timeline_.now;
        const id<MTL4CommandBuffer> commands = frame->commands;
        MTL4CommitOptions* const options = [MTL4CommitOptions new];
        [options addFeedbackHandler:^(id<MTL4CommitFeedback> feedback) {
            frame->completed = now();
            const auto start = feedback.GPUStartTime;
            const auto elapsed = feedback.GPUEndTime - start;
            const auto wall = std::chrono::duration<double>(frame->completed - frame->submitted).count();
            frame->seconds = start > 0.0 && elapsed > 0.0 && elapsed <= wall ? std::optional{elapsed} : std::nullopt;
            frame->error = feedback.error;
            dispatch_group_notify(frame->commit_returned, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                frame->retire();
                dispatch_semaphore_signal(frame->gpu_completed);
            });
        }];
        const bool overlap = !settled && pace_.share >= scheduling_pace_most.share;
        [frame->encoder barrierAfterStages:MTLStageAll beforeQueueStages:MTLStageAll visibilityOptions:every_write];
        [frame->encoder endEncoding];
        [frame->resident commit];
        [commands useResidencySet:frame->resident];
        [commands endCommandBuffer];
        frame_ = nullptr;
        frame->submitted = now();
        dispatch_group_async(frame->commit_returned, machine_.submissions_, ^{
            frame->commit_result = contain([&] -> std::expected<void, Failure> {
                const id<MTL4CommandBuffer> recorded = frame->commands;
                [frame->queue commit:&recorded count:1U options:options];
                return {};
            }).transform_error([&](Failure cause) {
                frame->retire();
                return cause;
            });
        });
        machine_.last_queue_ = queue_;
        ++machine_.submitted_count_;
        const bool accepted = dispatch_group_wait(frame->commit_returned, deadline_after(static_cast<double>(pace_.timeout))) == 0 && frame->commit_result;
        return release(accepted && overlap ? Machine::max_pending_buffers : 0UZ);
    };
    return frame_ == nullptr ? std::expected<void, Failure>{} : settle(Machine::max_pending_buffers).and_then(send);
}

auto Schedule::release(std::size_t remaining) -> std::expected<void, Failure> {
    const auto owned = std::move(turn_);
    return settle(remaining);
}

auto Schedule::settle(std::size_t remaining) -> std::expected<void, Failure> {
    const auto patience = static_cast<double>(pace_.timeout);
    const auto land = [&](Command_slot& frame) {
        const auto last = clock_time(frame.clock, &scheduling_clock::completed);
        const auto outcome = frame.error != nil ? failure(frame.error, "the GPU stopped") : frame.commit_result;
        const auto occupied = frame.seconds.value_or(std::max(0.0, std::chrono::duration<double>(frame.completed - std::max(frame.submitted, last)).count()));
        const auto alone = frame.workloads.size() == 1U && occupied > 0.0 ? std::optional{occupied} : std::nullopt;
        const auto observed = frame.seconds ? frame.seconds : alone;
        const auto ended = std::max(last, frame.commit_result ? frame.completed : timeline_.now());
        *frame.completion_result = drained(*frame.completion_result, outcome.transform([&] { std::ranges::for_each(observed, [&](double elapsed) { frame.learn(elapsed); }); }));
        machine_.submissions_revoked_ = machine_.submissions_revoked_ || fault_of(frame.error) == Fault::submissions_refused;
        advance_clock(frame.clock, &scheduling_clock::completed, ended);
        advance_clock(frame.clock, &scheduling_clock::resume, ended + steady_duration(occupied * (1.0 / static_cast<double>(frame.pace.share) - 1.0)));
        ++machine_.completed_count_;
        {
            const auto took = frame.seconds.value_or(0.0);
            const std::unique_lock counting{machine_.state_mutex_};
            const auto& [longest, seconds, peak] = machine_.usage_;
            machine_.usage_ = {.longest = std::max(longest, took), .seconds = seconds + took, .peak = std::max(peak, frame.in_flight.bytes)};
        }
        frame.clear();
        return std::expected<void, Failure>{};
    };
    const auto pending = machine_.submitted_count_ - machine_.completed_count_;
    const auto landed = data::outcomes::each(std::views::indices(pending), [&](std::size_t index) -> std::expected<void, Failure> {
        auto& frame = *machine_.command_slots_[machine_.completed_count_ % machine_.command_slots_.size()];
        const auto deadline = std::max(frame.submitted, clock_time(frame.clock, &scheduling_clock::completed)) + steady_duration(patience);
        const auto left = std::chrono::duration<double>(deadline - timeline_.now()).count();
        const bool wait = pending - index > remaining;
        const auto until = wait && left > 0.0 ? deadline_after(left) : DISPATCH_TIME_NOW;
        const bool completed = dispatch_group_wait(frame.commit_returned, until) == 0 && (!frame.commit_result || dispatch_semaphore_wait(frame.gpu_completed, until) == 0);
        frame.timed_out = !completed && (wait || left <= 0.0);
        return frame.timed_out ? failure(Cause::timed_out, std::format("a command has remained the oldest outstanding GPU work for {} s", pace_.timeout))
               : completed     ? land(frame)
                               : std::expected<void, Failure>{};
    }).and_then([&] {
        return machine_.submissions_revoked_ ? failure(Cause::timed_out, "the system takes no more GPU work from this process after repeated faults") : std::expected<void, Failure>{};
    });
    return drained(*completion_result_, landed);
}

}

#pragma clang assume_nonnull end
