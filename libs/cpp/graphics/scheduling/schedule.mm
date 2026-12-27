#include "graphics/scheduling/schedule.hpp"

#import <IOSurface/IOSurfaceObjC.h>

#include <algorithm>
#include <bit>
#include <chrono>
#include <cmath>
#include <limits>
#include <map>
#include <semaphore>
#include <thread>

#include "graphics/scheduling/transients.hpp"
#include "graphics/shading/grid.h"

#pragma clang assume_nonnull begin

namespace graphics::scheduling {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto constant_bytes = 1UZ << 18U;
constexpr auto constant_alignment = 16UZ;
constexpr auto inline_limit = 4UZ << 10U;
constexpr scheduling_pace least_pace{.command = 0.0F, .share = 0.05F, .patience = 0.1F};
constexpr scheduling_pace most_pace{.command = 0.1F, .share = 1.0F, .patience = 60.0F};
constexpr MTLStages work_stages = MTLStageDispatch | MTLStageBlit | MTLStageAccelerationStructure;
constexpr MTL4VisibilityOptions every_write = MTL4VisibilityOptionDevice | MTL4VisibilityOptionResourceAlias;

// --- [TYPES] ---------------------------------------------------------------------------

struct Resource_storage {
    id<MTLAllocation> allocation;
    id<MTLAllocation> root;
    NSRange placement{};
    NSRange mapped{};
    IOSurfaceID surface{};
    bool written{};

    auto overlaps(const Resource_storage& other) const -> bool {
        return root == other.root || (surface != 0U && surface == other.surface) || (allocation == other.allocation && NSIntersectionRange(placement, other.placement).length != 0U)
               || NSIntersectionRange(mapped, other.mapped).length != 0U;
    }
};

}

struct Machine::Command_slot {
    id<MTL4CommandAllocator> allocator;
    id<MTL4CommandBuffer> commands;
    id<MTLResidencySet> resident;
    id<MTL4ArgumentTable> table;
    id<MTLBuffer> constants;
    dispatch_group_t commit_returned{dispatch_group_create()};
    dispatch_semaphore_t gpu_completed{dispatch_semaphore_create(0)};
    id<MTL4ComputeCommandEncoder> _Nullable encoder{};
    std::size_t constant_offset{};
    std::vector<Resource_storage> touched{};
    NSMutableSet<id<MTLAllocation>>* resources{[NSMutableSet new]};
    std::vector<std::function<void()>> encodings{};
    std::map<std::shared_ptr<Timing>, std::optional<double>> workloads{};
    double predicted_duration{};
    std::shared_ptr<std::expected<void, Failure>> completion_result{};
    id<MTL4CommandQueue> _Nullable queue{};
    id _Nullable backing{};
    std::chrono::steady_clock::time_point submitted{};
    std::chrono::steady_clock::time_point completed{};
    std::optional<double> seconds{};
    NSError* _Nullable error{};
    std::expected<void, Failure> commit_result{};
    std::uint64_t allocated{};
    scheduling_pace pace{};
    bool timed_out{};

    auto update_timing(double elapsed) const -> void;

    auto retain_resident(id<MTLAllocation> allocation) const -> void;

    auto retire() -> void;
    auto clear() -> void;

    auto store(std::span<const std::byte> bytes) -> std::expected<MTLGPUAddress, Failure>;

    auto order_accesses(std::span<const Access> accesses) -> void;

    auto dispatch(const Pass& pass, const Pipeline& pipeline, simd_ulong3 group, simd_ulong3 origin, simd_ulong3 extent) -> std::expected<void, Failure>;
};

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PACING]

auto clamp_pace_value(float value, float least, float most) -> float { return std::fmin(std::fmax(value, least), most); }

auto normalized_pace(scheduling_pace pace) -> scheduling_pace {
    const auto& given = pace.command > 0.0F ? pace : scheduling_pace_shared;
    return {
        .command = clamp_pace_value(given.command, least_pace.command, most_pace.command),
        .share = clamp_pace_value(given.share, least_pace.share, most_pace.share),
        .patience = clamp_pace_value(given.patience, least_pace.patience, most_pace.patience)
    };
}

auto deadline_after(double seconds) -> dispatch_time_t { return dispatch_time(DISPATCH_TIME_NOW, static_cast<std::int64_t>(seconds * static_cast<double>(NSEC_PER_SEC))); }

auto steady_duration(double seconds) -> std::chrono::steady_clock::duration { return std::chrono::duration_cast<std::chrono::steady_clock::duration>(std::chrono::duration<double>{seconds}); }

// --- [MEMORY]

auto storage_of(id<MTLAllocation> allocation, bool written = false) -> Resource_storage {
    const id<MTLTexture> texture = [allocation respondsToSelector:@selector(parentTexture)] ? static_cast<id<MTLTexture>>(allocation) : nil;
    const id<MTLResource> parent = texture.parentTexture;
    const id<MTLResource> backing = parent != nil ? parent : texture.buffer;
    const auto allocation_storage = [&] {
        const id<MTLResource> resource = [allocation respondsToSelector:@selector(heap)] ? static_cast<id<MTLResource>>(allocation) : nil;
        const id<MTLHeap> heap = resource.heap;
        const id<MTLBuffer> buffer = [allocation conformsToProtocol:@protocol(MTLBuffer)] ? static_cast<id<MTLBuffer>>(allocation) : nil;
        const auto surface = (__bridge IOSurface*)texture.iosurface;
        return Resource_storage{
            .allocation = heap != nil ? static_cast<id<MTLAllocation>>(heap) : allocation,
            .root = allocation,
            .placement = heap != nil && heap.type == MTLHeapTypePlacement ? NSMakeRange(resource.heapOffset, resource.allocatedSize) : NSRange{},
            .mapped = buffer != nil && buffer.storageMode == MTLStorageModeShared ? NSMakeRange(std::bit_cast<std::uintptr_t>(buffer.contents), buffer.length) : NSRange{},
            .surface = surface.surfaceID,
            .written = written
        };
    };
    return backing != nil ? storage_of(backing, written) : allocation_storage();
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

auto nonempty(const Pass& pass) -> bool { return simd_all(grid_dimensions(pass.grid) > 0U); }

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
    const auto extent = grid_dimensions(pass.grid);
    const auto origin = grid_dimensions(pass.origin);
    const auto biggest = std::numeric_limits<std::uint32_t>::max();
    const bool fits = simd_all(extent <= biggest) && simd_all(origin <= biggest) && simd_all(extent - 1U <= biggest - origin);
    const bool slots = pass.textures.size() <= texture_slots && std::ranges::all_of(pass.arguments, [](const Argument& argument) static { return argument.slot < grid_origin_slot; });
    const bool strided = std::ranges::any_of(pass.arguments, [](const Argument& argument) static {
        return argument.value.visit(Overloaded{
            [](const Range& range) static { return range.stride > 0U; }, [](const std::vector<std::byte>&) static { return false; }, [](id<MTLAccelerationStructure>) static { return false; }
        });
    });
    const auto addressing = [](bool matches) static { return Rule{.holds = matches, .reason = "must declare a strided partition together with its strided buffers"}; };
    const auto partition = pass.partition.visit(Overloaded{
        [&](Axes) { return addressing(!strided); },
        [&](Strided) { return addressing(strided); },
        [&](Collective) { return strided ? addressing(false) : Rule{.holds = simd_equal(extent, wanted), .reason = "requires one complete group"}; }
    });
    const auto memory = state.device.maxThreadgroupMemoryLength;
    const auto statically_used = state.staticThreadgroupMemoryLength;
    const auto available = memory - std::min(memory, statically_used);
    const bool scratch = (!pipeline.needs_scratch() || pass.scratch > 0U) && pass.scratch <= available && aligned(pass.scratch, constant_alignment) <= available;
    return valid({{.holds = fits, .reason = "exceeds the kernel's coordinate range"},
                     {.holds = slots, .reason = "exceeds the argument slots available to the kernel"},
                     partition,
                     {.holds = strided || pipeline.uses_buffer(grid_origin_slot) || simd_all(origin == 0U), .reason = "has no grid origin binding"},
                     {.holds = scratch, .reason = "requires a scratch allocation within the available threadgroup memory"},
                     {.holds = allowed, .reason = "requests a group outside the pipeline's dimensions"},
                     {.holds = allowed && pass.weight >= 0.0 && std::isfinite(dispatch_work(state, wanted, extent, pass.weight)), .reason = "requires a finite nonnegative workload"}})
        .transform_error(
            [&](const Failure& cause) { return Failure{.cause = cause.cause, .message = std::format("'{}' in groups of {} {}", pass.kernel.name, format_dimensions(wanted), cause.message)}; })
        .transform([&] { return wanted; });
}

// --- [ARGUMENT_BINDINGS]

auto bind_arguments(const Pass& pass, const Pipeline& pipeline, simd_ulong3 origin, simd_ulong3 extent, auto image, auto memory, auto constants, auto structure) -> std::expected<void, Failure> {
    const auto absent_texture = [&](std::size_t slot) { return pipeline.uses_texture(slot); };
    const auto absent_buffer = [&](std::size_t slot) { return slot != grid_origin_slot && pipeline.uses_buffer(slot) && !std::ranges::contains(pass.arguments, slot, &Argument::slot); };
    std::ranges::for_each(std::views::iota(pass.textures.size(), texture_slots) | std::views::filter(absent_texture), [&](std::size_t slot) { image(slot, nil); });
    std::ranges::for_each(std::views::indices(pass.textures.size()), [&](std::size_t slot) { image(slot, pass.textures[slot]); });
    std::ranges::for_each(std::views::indices(buffer_slots) | std::views::filter(absent_buffer), [&](std::size_t slot) { memory(slot, nil, 0U); });
    return each(pass.arguments, [&](const Argument& argument) {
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

auto scratch_bytes(const Pass& pass) -> std::optional<std::size_t> { return pass.scratch > 0U ? std::optional{aligned(pass.scratch, constant_alignment)} : std::nullopt; }

}

// --- [LEGACY_ENCODING]

auto load(const Pipelines& pipelines, std::span<const Pass> passes, scheduling_pace pace) -> double {
    auto seconds = passes | std::views::filter(nonempty) | std::views::transform([&](const Pass& pass) {
        const auto estimate = [&](const Pipeline& pipeline) {
            return threadgroup_size(pass, pipeline)
                .transform([&](simd_ulong3 group) {
                    const auto cost = pass.timing_for(pipeline)->read();
                    return cost.isolate ? std::numeric_limits<double>::infinity() : cost.estimate(dispatch_work(pipeline.state(), group, grid_dimensions(pass.grid), pass.weight));
                })
                .value_or(std::numeric_limits<double>::infinity());
        };
        return pipelines.known(pass.kernel).transform(estimate).value_or(std::numeric_limits<double>::infinity());
    });
    return std::ranges::fold_left(seconds, 0.0, std::plus{}) / static_cast<double>(normalized_pace(pace).command);
}

auto encoded(Pipelines& pipelines, std::span<const Pass> passes, id<MTLComputeCommandEncoder> encoder, NSMutableSet<id<MTLAllocation>>* _Nullable retained) -> std::expected<void, Failure> {
    const auto keep = [&](id<MTLAllocation> _Nullable resource) { std::ranges::for_each(filled(resource), [&](id<MTLAllocation> allocation) { [retained addObject:allocation]; }); };
    const auto dispatched = [&](const Pass& pass, const Pipeline& pipeline, simd_ulong3 group) {
        const auto origin = grid_dimensions(pass.origin);
        const auto position = simd_uint(origin);
        [encoder memoryBarrierWithScope:MTLBarrierScopeBuffers | MTLBarrierScopeTextures];
        keep(pipeline.state());
        [encoder setComputePipelineState:pipeline.state()];
        [encoder setBytes:&position length:sizeof position atIndex:grid_origin_slot];
        std::ranges::for_each(pass.reached, [&](id<MTLAllocation> resource) {
            keep(resource);
            [encoder useResource:static_cast<id<MTLResource>>(resource) usage:MTLResourceUsageRead];
        });
        return bind_arguments(
            pass,
            pipeline,
            origin,
            grid_dimensions(pass.grid),
            [&](std::size_t slot, id<MTLTexture> _Nullable texture) {
                keep(texture);
                [encoder setTexture:texture atIndex:slot];
            },
            [&](std::size_t slot, id<MTLBuffer> _Nullable resource, std::size_t offset) {
                keep(resource);
                [encoder setBuffer:resource offset:offset atIndex:slot];
            },
            [&](std::size_t slot, std::span<const std::byte> inlined) {
                const auto copied = [&] -> std::expected<void, Failure> {
                    [encoder setBytes:inlined.data() length:inlined.size() atIndex:slot];
                    return {};
                };
                return !inlined.empty() && inlined.size() < inline_limit ? copied() : buffer(encoder.device, inlined).transform([&](id<MTLBuffer> held) {
                    keep(held);
                    [encoder setBuffer:held offset:0U atIndex:slot];
                });
            },
            [&](std::size_t slot, id<MTLAccelerationStructure> structure) -> std::expected<void, Failure> {
                keep(structure);
                [encoder setAccelerationStructure:structure atBufferIndex:slot];
                return {};
            })
            .transform([&] {
                std::ranges::for_each(scratch_bytes(pass), [&](std::size_t length) { [encoder setThreadgroupMemoryLength:length atIndex:0U]; });
                [encoder dispatchThreads:metal_size(dispatch_threads(pipeline.state(), group, grid_dimensions(pass.grid))) threadsPerThreadgroup:metal_size(group)];
            });
    };
    return each(passes | std::views::filter(nonempty), [&](const Pass& pass) {
        return pipelines.find(pass.kernel).and_then([&](const Pipeline& pipeline) {
            return threadgroup_size(pass, pipeline).and_then([&](simd_ulong3 group) { return dispatched(pass, pipeline, group); });
        });
    });
}

// --- [COMMAND_BUFFER_ENCODING]

auto Machine::Command_slot::update_timing(double elapsed) const -> void {
    const bool mixed = workloads.size() > 1U;
    const bool overrun = elapsed > static_cast<double>(pace.command);
    std::ranges::for_each(workloads, [&](const auto& share) {
        const auto& [timing, work] = share;
        timing->update([&](Cost prior) {
            prior.isolate = prior.isolate || overrun;
            return mixed || !work ? prior : prior.observed(*work, elapsed);
        });
    });
}

auto Machine::Command_slot::retain_resident(id<MTLAllocation> allocation) const -> void {
    [resident addAllocation:allocation];
    [resources addObject:allocation];
}

auto Machine::Command_slot::retire() -> void {
    encoder = nil;
    [resident removeAllAllocations];
    [resident commit];
    [resources removeAllObjects];
    encodings.clear();
    touched.clear();
    backing = nil;
    queue = nil;
}

auto Machine::Command_slot::clear() -> void {
    workloads.clear();
    predicted_duration = 0.0;
    completion_result.reset();
    error = nil;
    seconds.reset();
    commit_result = {};
    timed_out = false;
}

auto Machine::Command_slot::store(std::span<const std::byte> bytes) -> std::expected<MTLGPUAddress, Failure> {
    const auto length = aligned(bytes.size(), constant_alignment);
    const auto separate = [&] {
        return buffer(constants.device, bytes).transform([&](id<MTLBuffer> made) {
            retain_resident(made);
            return made.gpuAddress;
        });
    };
    const auto grown = [&] {
        return buffer(constants.device, constant_bytes, MTLResourceStorageModeShared).transform([&](id<MTLBuffer> made) {
            retain_resident(made);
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

auto Machine::Command_slot::order_accesses(std::span<const Access> accesses) -> void {
    auto used = accesses | std::views::transform([](const Access& access) static { return storage_of(access.resource, access.written); }) | std::ranges::to<std::vector>();
    const bool conflict = std::ranges::any_of(
        used, [&](const Resource_storage& next) { return std::ranges::any_of(touched, [&](const Resource_storage& prior) { return (prior.written || next.written) && prior.overlaps(next); }); });
    std::ranges::for_each(std::views::zip(used, accesses), [&](const auto& pair) {
        const auto& [memory, access] = pair;
        [resident addAllocation:memory.allocation];
        [resources addObject:access.resource];
    });
    const auto ordered = [&] {
        [encoder barrierAfterEncoderStages:work_stages beforeEncoderStages:work_stages visibilityOptions:every_write];
        return std::move(used);
    };
    const auto combined = [&] {
        touched.append_range(used);
        return std::move(touched);
    };
    touched = conflict ? ordered() : combined();
}

auto Machine::Command_slot::dispatch(const Pass& pass, const Pipeline& pipeline, simd_ulong3 group, simd_ulong3 origin, simd_ulong3 extent) -> std::expected<void, Failure> {
    std::vector<Access> accesses{};
    accesses.reserve(pass.textures.size() + pass.arguments.size() + pass.reached.size());
    const auto touch = [&](id<MTLAllocation> _Nullable resource, bool written) {
        std::ranges::for_each(filled(resource), [&](id<MTLAllocation> used) { accesses.push_back({.resource = used, .written = written}); });
    };
    std::ranges::for_each(pass.reached, [&](id<MTLAllocation> resource) { touch(resource, false); });
    return bind_arguments(
        pass,
        pipeline,
        origin,
        extent,
        [&](std::size_t slot, id<MTLTexture> _Nullable texture) {
            [table setTexture:(texture != nil ? texture.gpuResourceID : MTLResourceID{}) atIndex:slot];
            touch(texture, pipeline.writes_texture(slot));
        },
        [&](std::size_t slot, id<MTLBuffer> _Nullable resource, std::size_t offset) {
            touch(resource, pipeline.writes_buffer(slot));
            [table setAddress:resource.gpuAddress + offset atIndex:slot];
        },
        [&](std::size_t slot, std::span<const std::byte> inlined) { return store(inlined).transform([&](MTLGPUAddress place) { [table setAddress:place atIndex:slot]; }); },
        [&](std::size_t slot, id<MTLAccelerationStructure> structure) -> std::expected<void, Failure> {
            touch(structure, false);
            [table setResource:structure.gpuResourceID atBufferIndex:slot];
            return {};
        })
        .and_then([&] { return store(bytes(simd_uint(origin))); })
        .transform([&](MTLGPUAddress place) {
            [table setAddress:place atIndex:grid_origin_slot];
            order_accesses(accesses);
            retain_resident(pipeline.state());
            [encoder setArgumentTable:table];
            [encoder setComputePipelineState:pipeline.state()];
            std::ranges::for_each(scratch_bytes(pass), [&](std::size_t length) { [encoder setThreadgroupMemoryLength:length atIndex:0U]; });
            [encoder dispatchThreads:metal_size(dispatch_threads(pipeline.state(), group, extent)) threadsPerThreadgroup:metal_size(group)];
        });
}

// --- [DEVICE_STATE]

auto Machine::open(std::unique_ptr<Pipelines> pipelines) -> std::expected<std::unique_ptr<Machine>, Failure> {
    const auto device = pipelines->device();
    MTL4ArgumentTableDescriptor* const slots = [MTL4ArgumentTableDescriptor new];
    slots.maxBufferBindCount = buffer_slots;
    slots.maxTextureBindCount = texture_slots;
    slots.initializeBindings = YES;
    std::unique_ptr<Machine> made{new Machine{std::move(pipelines)}};
    return each(made->command_slots_, [&](std::shared_ptr<Command_slot>& frame) -> std::expected<void, Failure> {
        NSError* error = nil;
        const id<MTL4CommandAllocator> allocator = [device newCommandAllocator];
        const id<MTL4CommandBuffer> commands = [device newCommandBuffer];
        const id<MTLResidencySet> resident = [device newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:&error];
        const id<MTL4ArgumentTable> table = [device newArgumentTableWithDescriptor:slots error:&error];
        const id<MTLBuffer> constants = [device newBufferWithLength:constant_bytes options:MTLResourceStorageModeShared];
        frame = std::make_shared<Command_slot>(Command_slot{.allocator = allocator, .commands = commands, .resident = resident, .table = table, .constants = constants});
        const bool whole = allocator != nil && commands != nil && resident != nil && table != nil && constants != nil;
        return whole ? std::expected<void, Failure>{} : failure(error, "command memory ran out", Cause::out_of_memory);
    }).transform([&] { return std::move(made); });
}

auto Machine::usage() const -> Usage {
    const std::unique_lock counting{state_mutex_};
    return usage_;
}

// --- [SCHEDULE_LIFETIME]

Schedule::Schedule(Machine& machine, id<MTL4CommandQueue> queue, scheduling_pace pace, id _Nullable backing, Timeline timeline)
    : machine_{machine}, queue_{queue}, backing_{backing}, timeline_{std::move(timeline)}, pace_{normalized_pace(pace)} {}

Schedule::~Schedule() { abandon(); }

auto Schedule::Release::operator()(Machine* const machine) const noexcept -> void {
    {
        const std::unique_lock held{machine->state_mutex_};
        machine->owner_ = {};
    }
    machine->available_.notify_one();
}

auto Schedule::abandon() -> void {
    std::ranges::for_each(target_of(std::to_address(frame_)), [](Machine::Command_slot& frame) static {
        [frame.encoder endEncoding];
        [frame.commands endCommandBuffer];
        frame.retire();
        frame.clear();
    });
    frame_.reset();
}

// --- [PASS_ENCODING]

struct Schedule::Partition {
    double minimum{};
    double rejected{std::numeric_limits<double>::infinity()};

    auto exceeds(Cost prior, double work, double budget) const -> bool {
        const auto forecast = prior.seconds + prior.rate * (work - prior.measured);
        const bool saturated = prior.seconds > budget && prior.seconds <= minimum;
        const auto limit = saturated ? std::min(prior.seconds + budget, 2.0 * budget) : budget;
        return work >= rejected || work > 2.0 * prior.measured || forecast > limit;
    }

    auto observed(Cost prior, Cost current, double budget, bool divisible) -> void {
        const bool irreducible = !divisible && prior.same_size(current.measured) && std::min(prior.seconds, current.seconds) > budget;
        const auto range = std::abs(current.seconds - prior.seconds);
        const auto upper = std::min(std::max(current.seconds, prior.seconds) + range, 2.0 * budget);
        const bool raised = irreducible && upper > minimum;
        minimum = raised ? upper : minimum;
        const bool overrun = divisible && current.seconds > std::max(budget, minimum);
        rejected = raised ? std::numeric_limits<double>::infinity() : overrun ? std::min(rejected, current.measured) : rejected;
    }
};

auto Schedule::run(const Pass& pass) -> std::expected<void, Failure> { return run(std::span{&pass, 1UZ}); }

auto Schedule::run(std::span<const Pass> passes) -> std::expected<void, Failure> {
    return record([&] {
        auto& pipelines = machine_.pipelines();
        auto filled = passes | std::views::filter(nonempty);
        const bool ready = std::ranges::all_of(filled, [&](const Pass& pass) { return pipelines.known(pass.kernel).has_value(); });
        const auto prepared = [&] { return submit().and_then([&] { return pipelines.prepare(filled | std::views::transform(&Pass::kernel) | std::ranges::to<std::vector>()); }); };
        return (ready ? std::expected<void, Failure>{} : prepared()).and_then([&] {
            return each(filled, [&](const Pass& pass) {
                const auto& pipeline = *pipelines.known(pass.kernel);
                Partition partition{};
                return threadgroup_size(pass, pipeline).and_then([&](simd_ulong3 group) {
                    return encode_partition(partition, pass, pipeline, group, grid_dimensions(pass.origin), grid_dimensions(pass.grid));
                });
            });
        });
    });
}

auto Schedule::run(const Command& command) -> std::expected<void, Failure> {
    const auto encode = [&] -> std::expected<void, Failure> {
        frame_->order_accesses(command.touched);
        frame_->encodings.emplace_back(std::bind_front(command.encode, frame_->encoder))();
        return {};
    };
    Partition partition{};
    return record([&] { return command.bytes == 0U ? encode_in_separate_buffer(encode) : encode_with_budget(partition, machine_.transfer_cost_, static_cast<double>(command.bytes), encode); });
}

auto Schedule::run(const Framework& framework) -> std::expected<void, Failure> {
    return record([&] {
        return encode_in_separate_buffer([&] -> std::expected<void, Failure> {
            frame_->order_accesses(framework.touched);
            [std::exchange(frame_->encoder, nil) endEncoding];
            frame_->encodings.emplace_back(std::bind_front(framework.encode, frame_->commands))();
            return {};
        });
    });
}

auto Schedule::copy(id<MTLTexture> from, id<MTLTexture> into) -> std::expected<void, Failure> {
    const auto encode = [=](id<MTL4ComputeCommandEncoder> encoder) { [encoder copyFromTexture:from toTexture:into]; };
    return run(Command{.touched = {{.resource = from, .written = false}, {.resource = into, .written = true}}, .encode = encode, .bytes = into.allocatedSize});
}

auto Schedule::fill(Range range, std::uint8_t value) -> std::expected<void, Failure> {
    const auto length = range.buffer.length - std::min<std::size_t>(range.offset, range.buffer.length);
    const auto encode = [=](id<MTL4ComputeCommandEncoder> encoder) { [encoder fillBuffer:range.buffer range:NSMakeRange(range.offset, length) value:value]; };
    return length == 0U ? std::expected<void, Failure>{} : run(Command{.touched = {{.resource = range.buffer, .written = true}}, .encode = encode, .bytes = length});
}

auto Schedule::finish(std::expected<void, Failure> recorded) -> std::expected<void, Failure> {
    return record([&] {
        return std::move(recorded).and_then([&] { return frame_ != nullptr ? submit(true) : claim().and_then([&] { return release(0UZ); }); }).transform([&] { machine_.pipelines().save(); });
    });
}

// --- [DISPATCH_PARTITIONING]

auto Schedule::encode_partition(Partition& partition, const Pass& pass, const Pipeline& pipeline, simd_ulong3 group, simd_ulong3 origin, simd_ulong3 extent) -> std::expected<void, Failure> {
    const auto work = dispatch_work(pipeline.state(), group, extent, pass.weight);
    const auto axes = pass.partition.visit<unsigned>(Overloaded{
        [&](Axes tiles) { return pipeline.uses_buffer(grid_origin_slot) ? std::to_underlying(tiles) : 0U; },
        [](Strided) static { return std::to_underlying(Axes::x); },
        [](Collective) static { return 0U; }
    });
    const auto permitted = [&](std::size_t side) { return ((axes >> side) & 1U) != 0U; };
    const bool chosen = pass.group || pipeline.needs_scratch() || simd_all(grid_dimensions(pipeline.state().requiredThreadsPerThreadgroup) > 0U);
    const bool multiple = std::ranges::any_of(std::views::indices(3UZ), [&](std::size_t side) { return permitted(side) && extent[side] > group[side]; });
    const auto& timing = pass.timing_for(pipeline);
    const auto grain = chosen || multiple || timing->read().measured == 0.0 ? group : simd_ulong3{pipeline.state().threadExecutionWidth, 1U, 1U};
    const simd_ulong3 cuts = (extent - 1U) / grain;
    const auto cut_count = [&](std::size_t side) { return permitted(side) ? cuts[side] : 0U; };
    const auto axis = std::ranges::max(std::views::indices(3UZ), {}, cut_count);
    const auto split = [&] {
        simd_ulong3 first{};
        first[axis] = (cuts[axis] + 1U) / 2U * grain[axis];
        auto near = extent;
        near[axis] = first[axis];
        return encode_partition(partition, pass, pipeline, group, origin, near).and_then([&] { return encode_partition(partition, pass, pipeline, group, origin + first, extent - first); });
    };
    const auto encode = [&] { return frame_->dispatch(pass, pipeline, group, origin, extent); };
    return cut_count(axis) > 0U ? encode_with_budget(partition, timing, work, encode, std::cref(split)) : encode_with_budget(partition, timing, work, encode);
}

auto Schedule::encode_with_budget(Partition& partition, const std::shared_ptr<Timing>& timing, double work, std::invocable auto encode, std::function<std::expected<void, Failure>()> split)
    -> std::expected<void, Failure> {
    return begin().and_then([&] {
        const auto cost = timing->read();
        const auto predicted = cost.estimate(work);
        const auto budget = static_cast<double>(pace_.command);
        const bool probing = work > cost.measured || cost.isolate || predicted > budget;
        const bool full = !frame_->workloads.empty() && (probing || frame_->predicted_duration + predicted > budget);
        const auto next = [&] { return encode_with_budget(partition, timing, work, encode, std::move(split)); };
        const auto account = [&] {
            const auto [slot, first] = frame_->workloads.try_emplace(timing);
            slot->second = first ? std::optional{work} : std::nullopt;
            frame_->predicted_duration += predicted;
            const auto measure = [&] { return submit(true).transform([&] { partition.observed(cost, timing->read(), budget, split != nullptr); }); };
            return probing ? measure() : std::expected<void, Failure>{};
        };
        return split && partition.exceeds(cost, work, budget) ? split() : full ? submit().and_then(next) : encode().and_then(account);
    });
}

auto Schedule::encode_in_separate_buffer(std::invocable auto encode) -> std::expected<void, Failure> {
    return submit().and_then([&] { return begin(); }).and_then(encode).and_then([&] { return submit(); });
}

// --- [RECORDING]

auto Schedule::record(std::invocable auto operation) -> std::expected<void, Failure> {
    const auto perform = [&] {
        auto result = contain(operation);
        const auto failed = [&] {
            abandon();
            const bool pending = completion_result_.use_count() > 1 && result.error().cause != Cause::endless;
            const auto completion = pending ? claim().and_then([&] { return release(0UZ); }) : std::expected<void, Failure>{};
            turn_.reset();
            const bool outstanding = !completion && completion_result_.use_count() > 1;
            return drained(result, outstanding ? failure(Cause::endless, completion.error().message) : completion);
        };
        return !result && (turn_ || completion_result_.use_count() > 1) ? failed() : std::move(result);
    };
    return exclusive(recording_, [&] {
        const bool owner = !turn_ || machine_.owner_ == std::this_thread::get_id();
        return owner ? perform() : failure(Cause::invalid, "the open schedule belongs to another thread");
    });
}

// --- [SUBMISSION]

auto Schedule::claim() -> std::expected<void, Failure> {
    const auto acquire = [&] {
        const auto thread = std::this_thread::get_id();
        std::unique_lock held{machine_.state_mutex_};
        const auto wait = [&] -> std::expected<void, Failure> {
            const auto unclaimed = [&] { return machine_.owner_ == std::thread::id{}; };
            const auto interrupted = [&] {
                return failure(
                    Cause::failed, timeline_.stop.stop_requested() ? "GPU scheduling was cancelled" : std::format("another schedule of this machine kept its command open for {} s", pace_.patience));
            };
            return machine_.available_.wait_for(held, timeline_.stop, std::chrono::duration<double>{pace_.patience}, unclaimed) ? std::expected<void, Failure>{} : interrupted();
        };
        const bool reentered = dispatch_get_specific(&machine_) != nullptr || machine_.owner_ == thread;
        return (reentered ? failure(Cause::invalid, "a schedule already owns this machine on the calling thread") : wait()).transform([&] {
            machine_.owner_ = thread;
            turn_.reset(&machine_);
        });
    };
    return turn_ ? std::expected<void, Failure>{} : acquire();
}

auto Schedule::begin() -> std::expected<void, Failure> {
    const auto reset = [&] {
        frame_ = machine_.command_slots_[machine_.submitted_count_ % machine_.command_slots_.size()];
        frame_->completion_result = completion_result_;
        frame_->pace = pace_;
        frame_->queue = queue_;
        frame_->backing = backing_;
        frame_->constant_offset = 0U;
        [frame_->allocator reset];
        [frame_->commands beginCommandBufferWithAllocator:frame_->allocator];
        @autoreleasepool {
            frame_->encoder = [frame_->commands computeCommandEncoder];
        }
        [frame_->encoder barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageAll visibilityOptions:every_write];
        frame_->retain_resident(frame_->constants);
        return frame_->encoder != nil ? std::expected<void, Failure>{} : failure(Cause::out_of_memory, "command memory ran out");
    };
    const auto prior = [&] {
        const bool pending = machine_.submitted_count_ != machine_.completed_count_;
        const bool ordered = pending && !machine_.command_slots_[machine_.completed_count_ % machine_.command_slots_.size()]->timed_out && machine_.last_queue_ == queue_;
        return settle(ordered ? Machine::max_pending_buffers : 0UZ);
    };
    const auto available = [&] {
        const auto remaining = machine_.resume_after_ - timeline_.now();
        const auto wait = [&] {
            std::binary_semaphore cancelled{0};
            const std::stop_callback wake{timeline_.stop, [&] { cancelled.release(); }};
            return !cancelled.try_acquire_for(remaining) && timeline_.now() >= machine_.resume_after_;
        };
        const bool ready = remaining <= std::chrono::steady_clock::duration::zero() || (remaining <= steady_duration(static_cast<double>(pace_.patience)) && wait());
        const bool stopped = timeline_.stop.stop_requested();
        const auto* const reason = stopped ? "GPU scheduling was cancelled" : "the previous GPU commands are still within their pacing interval";
        return ready && !stopped ? reset() : failure(Cause::failed, reason);
    };
    return frame_ != nullptr ? *completion_result_ : claim().and_then(prior).and_then(available);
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
        const bool overlap = !settled && frame->encoder != nil && pace_.share >= most_pace.share;
        [frame->encoder barrierAfterStages:work_stages beforeQueueStages:MTLStageAll visibilityOptions:every_write];
        [frame->encoder endEncoding];
        [frame->resident commit];
        frame->allocated = frame->resident.allocatedSize;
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
        const bool accepted = dispatch_group_wait(frame->commit_returned, deadline_after(static_cast<double>(pace_.patience))) == 0 && frame->commit_result;
        return release(accepted && overlap ? Machine::max_pending_buffers : 0UZ);
    };
    return frame_ == nullptr ? std::expected<void, Failure>{} : settle(Machine::max_pending_buffers).and_then(send);
}

auto Schedule::release(std::size_t remaining) -> std::expected<void, Failure> {
    const auto owned = std::move(turn_);
    return settle(remaining);
}

auto Schedule::settle(std::size_t remaining) -> std::expected<void, Failure> {
    const auto patience = static_cast<double>(pace_.patience);
    const auto land = [&](Machine::Command_slot& frame) {
        const auto took = frame.seconds.value_or(0.0);
        const auto outcome = frame.error != nil ? failure(frame.error, "the GPU stopped") : frame.commit_result;
        const auto oldest = std::max(frame.submitted, machine_.last_completion_);
        const auto occupied = frame.seconds.value_or(std::max(0.0, std::chrono::duration<double>(frame.completed - oldest).count()));
        const auto observation = frame.seconds.or_else([&] { return frame.workloads.size() == 1U && occupied > 0.0 ? std::optional{occupied} : std::nullopt; });
        *frame.completion_result = drained(*frame.completion_result, outcome.transform([&] { std::ranges::for_each(observation, [&](double elapsed) { frame.update_timing(elapsed); }); }));
        machine_.submissions_revoked_ = machine_.submissions_revoked_ || fault_of(frame.error) == Fault::submissions_refused;
        const auto rest = occupied * (1.0 / static_cast<double>(frame.pace.share) - 1.0);
        machine_.last_completion_ = std::max(machine_.last_completion_, frame.commit_result ? frame.completed : timeline_.now());
        machine_.resume_after_ = std::max(machine_.resume_after_, machine_.last_completion_ + steady_duration(rest));
        ++machine_.completed_count_;
        const auto allocated = frame.allocated;
        {
            const std::unique_lock counting{machine_.state_mutex_};
            const auto& [longest, seconds, peak] = machine_.usage_;
            machine_.usage_ = {.longest = std::max(longest, took), .seconds = seconds + took, .peak = std::max(peak, allocated)};
        }
        frame.clear();
        return std::expected<void, Failure>{};
    };
    const auto pending = machine_.submitted_count_ - machine_.completed_count_;
    const auto landed = each(std::views::indices(pending), [&](std::size_t index) -> std::expected<void, Failure> {
        auto& frame = *machine_.command_slots_[machine_.completed_count_ % machine_.command_slots_.size()];
        const auto deadline = std::max(frame.submitted, machine_.last_completion_) + steady_duration(patience);
        const auto left = std::chrono::duration<double>(deadline - timeline_.now()).count();
        const bool wait = pending - index > remaining;
        const auto until = wait && left > 0.0 ? deadline_after(left) : DISPATCH_TIME_NOW;
        const bool completed = dispatch_group_wait(frame.commit_returned, until) == 0 && (!frame.commit_result || dispatch_semaphore_wait(frame.gpu_completed, until) == 0);
        frame.timed_out = !completed && (wait || left <= 0.0);
        return frame.timed_out ? failure(Cause::endless, std::format("a command has remained the oldest outstanding GPU work for {} s", pace_.patience))
               : completed     ? land(frame)
                               : std::expected<void, Failure>{};
    }).and_then([&] { return machine_.submissions_revoked_ ? failure(Cause::endless, "the system takes no more GPU work from this process after repeated faults") : std::expected<void, Failure>{}; });
    return drained(*completion_result_, landed);
}

}

#pragma clang assume_nonnull end
