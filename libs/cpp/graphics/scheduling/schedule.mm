#include "graphics/scheduling/schedule.hpp"

#include <any>
#include <cmath>
#include <limits>
#include <numeric>

#include "graphics/scheduling/transients.hpp"
#include "graphics/shading/grid.h"

#pragma clang assume_nonnull begin

namespace graphics::scheduling {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Memory {
    id<MTLAllocation> allocation;
    id<MTLAllocation> owner;
    std::size_t begin{};
    std::size_t end{std::numeric_limits<std::size_t>::max()};
    MTL4VisibilityOptions visibility{MTL4VisibilityOptionDevice};
    bool written{};
};

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto constant_bytes = 1UZ << 18U;
constexpr auto constant_alignment = 16UZ;
constexpr auto first_probe = 256.0;
constexpr auto probe_growth = 8.0;
constexpr auto settled_probe = 262144.0;
constexpr auto telling_share = 0.25;
constexpr auto clock_step = 1e-7;
constexpr scheduling_pace least_pace{.command = 0.0F, .share = 0.05F, .patience = 0.1F};
constexpr scheduling_pace most_pace{.command = 0.1F, .share = 1.0F, .patience = 60.0F};
constexpr MTLStages work_stages = MTLStageDispatch | MTLStageBlit | MTLStageAccelerationStructure;
constexpr MTL4VisibilityOptions every_write = MTL4VisibilityOptionDevice | MTL4VisibilityOptionResourceAlias;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto within(float value, float least, float most) -> float { return std::fmin(std::fmax(value, least), most); }

auto after(double seconds) -> dispatch_time_t { return dispatch_time(DISPATCH_TIME_NOW, static_cast<std::int64_t>(seconds * static_cast<double>(NSEC_PER_SEC))); }

auto unsettled(const Cost& cost, double work) -> bool { return cost.measured < settled_probe && work > cost.measured; }

auto expected_of(const Cost& cost, double work) -> double { return std::max(cost.floor, cost.seconds * work); }

// --- [MEMORY]

auto root_of(id<MTLAllocation> allocation) -> id<MTLAllocation> {
    const id<MTLTexture> texture = [allocation respondsToSelector:@selector(parentTexture)] ? static_cast<id<MTLTexture>>(allocation) : nil;
    const id<MTLResource> parent = texture.parentTexture;
    const id<MTLResource> backing = parent != nil ? parent : texture.buffer;
    return backing != nil ? root_of(backing) : allocation;
}

// --- [GRIDS]

auto sides_of(MTLSize size) -> simd_ulong3 { return {size.width, size.height, size.depth}; }

auto count_of(simd_ulong3 sides) -> std::size_t { return sides.x * sides.y * sides.z; }

auto lanes_of(simd_ulong3 extent, simd_ulong3 group, std::size_t width, bool fixed) -> std::size_t {
    const auto rounded = [&] { return count_of((extent + group - 1U) / group * group); };
    const auto packed = [&] {
        const auto full = extent / group;
        const auto rem = extent % group;
        const auto aligned = [&](std::size_t threads) { return (threads + width - 1U) / width * width; };
        return std::ranges::fold_left(std::views::indices(8UZ), 0UZ, [&](std::size_t sum, std::size_t corner) {
            const simd_ulong3 pick{(corner & 1UZ) != 0U ? rem.x : group.x, (corner & 2UZ) != 0U ? rem.y : group.y, (corner & 4UZ) != 0U ? rem.z : group.z};
            const simd_ulong3 groups{(corner & 1UZ) != 0U ? (rem.x > 0U ? 1UZ : 0UZ) : full.x, (corner & 2UZ) != 0U ? (rem.y > 0U ? 1UZ : 0UZ) : full.y,
                (corner & 4UZ) != 0U ? (rem.z > 0U ? 1UZ : 0UZ) : full.z};
            return sum + count_of(groups) * aligned(count_of(pick));
        });
    };
    return fixed ? rounded() : packed();
}

auto size_of(simd_ulong3 sides) -> MTLSize { return MTLSizeMake(sides.x, sides.y, sides.z); }

auto threads_of(id<MTLComputePipelineState> state, simd_ulong3 group, simd_ulong3 extent) -> MTLSize {
    return size_of(count_of(sides_of(state.requiredThreadsPerThreadgroup)) > 0U ? (extent + group - 1U) / group * group : extent);
}

auto spelled(simd_ulong3 sides) -> std::string {
    const std::array<std::size_t, 3> each_side{sides.x, sides.y, sides.z};
    return std::format("{} by {} by {}", each_side[0], each_side[1], each_side[2]);
}

auto group_of(const Pass& pass, id<MTLComputePipelineState> state) -> std::expected<simd_ulong3, Failure> {
    constexpr auto square = 8UZ;
    constexpr auto cube = 4UZ;
    const auto most = state.maxTotalThreadsPerThreadgroup;
    const auto lanes = state.threadExecutionWidth;
    const auto stated = sides_of(state.requiredThreadsPerThreadgroup);
    const bool fixed = count_of(stated) > 0U;
    const simd_ulong3 solid{square, std::clamp(most / square, 1UZ, square), std::clamp(most / (square * square), 1UZ, cube)};
    const simd_ulong3 flat{lanes, pass.grid.height > 1U ? std::clamp(most / lanes, 1UZ, square) : 1U, 1U};
    const auto wanted = pass.group ? sides_of(*pass.group) : fixed ? stated : pass.grid.depth > 1U ? solid : flat;
    const auto threads = count_of(wanted);
    const bool allowed = fixed ? simd_equal(wanted, stated) : threads > 0U && threads <= most;
    const auto limit = fixed ? std::format("requires {}", spelled(stated)) : std::format("allows 1 to {}", most);
    return allowed ? std::expected<simd_ulong3, Failure>{wanted}
                   : failure(Cause::invalid, std::format("'{}' wants groups of {}, {} threads, and its pipeline {}", pass.kernel.name, spelled(wanted), threads, limit));
}

}

// --- [ENCODERS] ------------------------------------------------------------------------

auto load(Pipelines& pipelines, std::span<const Pass> passes, scheduling_pace pace) -> double {
    const auto seconds = passes | std::views::transform([&](const Pass& pass) {
        const auto cost = pipelines.known(pass.kernel).transform([](const Pipeline& pipeline) static { return pipeline.cost; }).value_or(Cost{});
        return cost.measured > 0.0 ? cost.seconds * pass.weight * static_cast<double>(count_of(sides_of(pass.grid))) : std::numeric_limits<double>::infinity();
    });
    return std::ranges::fold_left(seconds, 0.0, std::plus{}) / static_cast<double>(pace.command > 0.0F ? pace.command : scheduling_pace_shared.command);
}

auto encoded(Pipelines& pipelines, std::span<const Pass> passes, id<MTLComputeCommandEncoder> encoder) -> std::expected<void, Failure> {
    const auto dispatched = [&](const Pass& pass, id<MTLComputePipelineState> state, simd_ulong3 group) {
        const auto origin = simd_uint(sides_of(pass.origin));
        [encoder memoryBarrierWithScope:MTLBarrierScopeBuffers | MTLBarrierScopeTextures];
        [encoder setComputePipelineState:state];
        [encoder setBytes:&origin length:sizeof origin atIndex:grid_origin_slot];
        std::ranges::for_each(std::views::indices(pass.textures.size()), [&](std::size_t slot) { [encoder setTexture:pass.textures[slot] atIndex:slot]; });
        std::ranges::for_each(pass.reached, [&](id<MTLAllocation> resource) { [encoder useResource:static_cast<id<MTLResource>>(resource) usage:MTLResourceUsageRead]; });
        return each(pass.arguments, [&](const Argument& argument) {
            return argument.value.visit<std::expected<void, Failure>>(Overloaded{
                [&](const Range& range) {
                    [encoder setBuffer:range.buffer offset:range.offset + range.stride * origin.x atIndex:argument.slot];
                    return std::expected<void, Failure>{};
                },
                [&](const std::vector<std::byte>& inlined) { return buffer(encoder.device, inlined).transform([&](id<MTLBuffer> held) { [encoder setBuffer:held offset:0U atIndex:argument.slot]; }); },
                [&](id<MTLAccelerationStructure> structure) {
                    [encoder setAccelerationStructure:structure atBufferIndex:argument.slot];
                    return std::expected<void, Failure>{};
                }
            });
        }).transform([&] { [encoder dispatchThreads:threads_of(state, group, sides_of(pass.grid)) threadsPerThreadgroup:size_of(group)]; });
    };
    return each(passes, [&](const Pass& pass) {
        return pipelines.find(pass.kernel).and_then([&](const Pipeline& pipeline) {
            return group_of(pass, pipeline.state).and_then([&](simd_ulong3 group) { return dispatched(pass, pipeline.state, group); });
        });
    });
}

// --- [FRAMES] --------------------------------------------------------------------------

struct Machine::Frame {
    id<MTL4CommandAllocator> allocator;
    id<MTL4CommandBuffer> commands;
    id<MTLResidencySet> resident;
    id<MTL4ArgumentTable> table;
    id<MTLBuffer> constants;
    dispatch_semaphore_t landed{dispatch_semaphore_create(0)};
    id<MTL4ComputeCommandEncoder> _Nullable encoder{};
    std::size_t stored{};
    std::vector<Memory> touched{};
    std::vector<std::any> held{};
    struct Share {
        Cost* cost;
        double work{};
    };

    std::vector<Share> shares{};
    std::shared_ptr<std::expected<void, Failure>> fate{};
    double seconds{};
    NSError* _Nullable error{};

    auto expected() const -> double {
        return std::ranges::fold_left(shares, 0.0, [](double sum, const Share& share) static { return sum + expected_of(*share.cost, share.work); });
    }

    auto keep(id<MTLAllocation> allocation) -> void {
        [resident addAllocation:allocation];
        held.emplace_back(allocation);
    }

    auto clear() -> void {
        [resident removeAllAllocations];
        [resident commit];
        held.clear();
        shares.clear();
    }

    auto store(std::span<const std::byte> bytes) -> std::expected<MTLGPUAddress, Failure> {
        const auto length = aligned(bytes.size(), constant_alignment);
        const auto grown = [&] {
            return buffer(constants.device, std::max(length, constant_bytes), MTLResourceStorageModeShared).transform([&](id<MTLBuffer> made) {
                keep(made);
                constants = made;
                stored = 0U;
            });
        };
        return (stored + length <= constants.length ? std::expected<void, Failure>{} : grown()).transform([&] {
            const auto start = std::exchange(stored, stored + length);
#pragma clang unsafe_buffer_usage begin
            std::ranges::copy(bytes, static_cast<std::byte*>(constants.contents) + start);
#pragma clang unsafe_buffer_usage end
            return constants.gpuAddress + start;
        });
    }

    auto order(std::span<const Access> accesses) -> void {
        const auto placed = [](const Access& access) static {
            const auto root = root_of(access.resource);
            const id<MTLResource> resource = [root respondsToSelector:@selector(heap)] ? static_cast<id<MTLResource>>(root) : nil;
            const id<MTLHeap> heap = resource.heap;
            const auto start = resource.heapOffset;
            return heap.type == MTLHeapTypePlacement && heap != nil
                       ? Memory{.allocation = heap, .owner = heap, .begin = start, .end = start + resource.allocatedSize, .visibility = every_write, .written = access.written}
                       : Memory{.allocation = heap != nil ? static_cast<id<MTLAllocation>>(heap) : root, .owner = root, .written = access.written};
        };
        const auto used = accesses | std::views::transform(placed) | std::ranges::to<std::vector>();
        const auto conflict = [&] {
            const auto visibility = std::ranges::fold_left(used, MTL4VisibilityOptions{MTL4VisibilityOptionNone}, [&](MTL4VisibilityOptions options, const Memory& next) {
                const bool met =
                    std::ranges::any_of(touched, [&](const Memory& prior) { return (prior.written || next.written) && prior.owner == next.owner && prior.begin < next.end && next.begin < prior.end; });
                return met ? options | next.visibility : options;
            });
            return visibility != MTL4VisibilityOptionNone ? std::optional{visibility} : std::nullopt;
        };
        std::ranges::for_each(conflict(), [&](MTL4VisibilityOptions visibility) {
            [encoder barrierAfterEncoderStages:work_stages beforeEncoderStages:work_stages visibilityOptions:visibility];
            touched.clear();
        });
        std::ranges::for_each(used, [&](const Memory& memory) { keep(memory.allocation); });
        held.append_range(accesses | std::views::transform(&Access::resource));
        touched.append_range(used);
    }

    auto dispatch(const Pass& pass, const Pipeline& pipeline, simd_ulong3 group, simd_ulong3 origin, simd_ulong3 extent) -> std::expected<void, Failure> {
        std::vector<Access> accesses{};
        const auto scratch = [&] { return pass.scratch > 0U ? std::optional{aligned(pass.scratch, constant_alignment)} : std::nullopt; };
        const auto touch = [&](auto resource, bool written) { accesses.insert(accesses.end(), resource != nil ? 1U : 0U, Access{.resource = resource, .written = written}); };
        std::ranges::for_each(std::views::indices(pass.textures.size()), [&](std::size_t slot) {
            [table setTexture:pass.textures[slot].gpuResourceID atIndex:slot];
            touch(pass.textures[slot], pipeline.written_textures.test(slot));
        });
        std::ranges::for_each(pass.reached, [&](id<MTLAllocation> resource) { touch(resource, false); });
        const auto outcome = each(pass.arguments, [&](const Argument& argument) {
            const auto address = [&](MTLGPUAddress place) { [table setAddress:place atIndex:argument.slot]; };
            return argument.value.visit<std::expected<void, Failure>>(Overloaded{
                [&](const Range& range) {
                    touch(range.buffer, pipeline.written_buffers.test(argument.slot));
                    address(range.buffer.gpuAddress + range.offset + range.stride * origin.x);
                    return std::expected<void, Failure>{};
                },
                [&](const std::vector<std::byte>& inlined) { return store(inlined).transform(address); },
                [&](id<MTLAccelerationStructure> structure) {
                    touch(structure, false);
                    [table setResource:structure.gpuResourceID atBufferIndex:argument.slot];
                    return std::expected<void, Failure>{};
                }
            });
        }).and_then([&] {
              return store(bytes(simd_uint(origin)));
          }).transform([&](MTLGPUAddress place) {
            [table setAddress:place atIndex:grid_origin_slot];
            order(accesses);
            keep(pipeline.state);
            [encoder setArgumentTable:table];
            [encoder setComputePipelineState:pipeline.state];
            std::ranges::for_each(scratch(), [&](std::size_t length) { [encoder setThreadgroupMemoryLength:length atIndex:0U]; });
            [encoder dispatchThreads:threads_of(pipeline.state, group, extent) threadsPerThreadgroup:size_of(group)];
        });
        std::ranges::for_each(std::views::indices(pass.textures.size()), [&](std::size_t slot) { [table setTexture:MTLResourceID {} atIndex:slot]; });
        std::ranges::for_each(pass.arguments, [&](const Argument& argument) { [table setAddress:0U atIndex:argument.slot]; });
        return outcome;
    }
};

// --- [MACHINE] -------------------------------------------------------------------------

auto Machine::open(std::unique_ptr<Pipelines> pipelines) -> std::expected<std::unique_ptr<Machine>, Failure> {
    const auto device = pipelines->device();
    MTL4ArgumentTableDescriptor* const slots = [MTL4ArgumentTableDescriptor new];
    slots.maxBufferBindCount = buffer_slots;
    slots.maxTextureBindCount = texture_slots;
    slots.initializeBindings = YES;
    std::unique_ptr<Machine> made{new Machine{std::move(pipelines)}};
    return each(made->frames_, [&](std::shared_ptr<Frame>& frame) -> std::expected<void, Failure> {
        NSError* error = nil;
        const id<MTL4CommandAllocator> allocator = [device newCommandAllocator];
        const id<MTL4CommandBuffer> commands = [device newCommandBuffer];
        const id<MTLResidencySet> resident = [device newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:&error];
        const id<MTL4ArgumentTable> table = [device newArgumentTableWithDescriptor:slots error:&error];
        const id<MTLBuffer> constants = [device newBufferWithLength:constant_bytes options:MTLResourceStorageModeShared];
        frame = std::make_shared<Frame>(Frame{.allocator = allocator, .commands = commands, .resident = resident, .table = table, .constants = constants});
        const bool whole = allocator != nil && commands != nil && resident != nil && table != nil && constants != nil;
        return whole ? std::expected<void, Failure>{} : failure(error, "command memory ran out", Cause::out_of_memory);
    }).transform([&] { return std::move(made); });
}

auto Machine::usage() const -> Usage {
    const std::unique_lock counting{counting_};
    return usage_;
}

// --- [LIFECYCLE] -----------------------------------------------------------------------

Schedule::Schedule(Machine& machine, id<MTL4CommandQueue> queue, scheduling_pace pace)
    : machine_{machine}, queue_{queue} {
    const auto& given = pace.command > 0.0F ? pace : scheduling_pace_shared;
    pace_ = {
        .command = within(given.command, least_pace.command, most_pace.command),
        .share = within(given.share, least_pace.share, most_pace.share),
        .patience = within(given.patience, least_pace.patience, most_pace.patience)
    };
}

Schedule::~Schedule() {
    std::ranges::for_each(target_of(std::to_address(frame_)), [](Machine::Frame& frame) static {
        [frame.encoder endEncoding];
        [frame.commands endCommandBuffer];
        frame.clear();
    });
    std::ignore = claimed_ ? dispatch_semaphore_signal(machine_.turn_) : std::intptr_t{};
}

// --- [WORK] ----------------------------------------------------------------------------

auto Schedule::run(const Pass& pass) -> std::expected<void, Failure> { return run(std::span{&pass, 1UZ}); }

auto Schedule::run(std::span<const Pass> passes) -> std::expected<void, Failure> {
    auto& pipelines = machine_.pipelines();
    auto filled = passes | std::views::filter([](const Pass& pass) static { return count_of(sides_of(pass.grid)) > 0U; });
    const bool ready = std::ranges::all_of(filled, [&](const Pass& pass) { return pipelines.known(pass.kernel).has_value(); });
    const auto prepared = [&] { return submit().and_then([&] { return pipelines.prepare(filled | std::views::transform(&Pass::kernel) | std::ranges::to<std::vector>()); }); };
    return (ready ? std::expected<void, Failure>{} : prepared()).and_then([&] {
        return each(filled, [&](const Pass& pass) {
            auto& pipeline = *pipelines.known(pass.kernel);
            return group_of(pass, pipeline.state).and_then([&](simd_ulong3 group) { return divided(pass, pipeline, group, sides_of(pass.origin), sides_of(pass.grid)); });
        });
    });
}

auto Schedule::run(const Command& command) -> std::expected<void, Failure> {
    const auto encode = [&] -> std::expected<void, Failure> {
        frame_->order(command.touched);
        frame_->held.emplace_back(command);
        command.encode(frame_->encoder);
        return {};
    };
    const auto moved = [&] { return placed(machine_.moving_, static_cast<double>(command.bytes), encode); };
    return command.bytes == 0U ? alone(encode) : begin().and_then(moved);
}

auto Schedule::run(const Framework& framework) -> std::expected<void, Failure> {
    return alone([&] -> std::expected<void, Failure> {
        frame_->order(framework.touched);
        frame_->held.emplace_back(framework);
        [std::exchange(frame_->encoder, nil) endEncoding];
        framework.encode(frame_->commands);
        return {};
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

auto Schedule::finish() -> std::expected<void, Failure> {
    const auto outcome = frame_ != nullptr ? submit(true) : claim().and_then([&] { return release(0UZ); });
    machine_.pipelines().save();
    return outcome;
}

// --- [DIVISION] ------------------------------------------------------------------------

auto Schedule::divided(const Pass& pass, Pipeline& pipeline, simd_ulong3 group, simd_ulong3 origin, simd_ulong3 extent) -> std::expected<void, Failure> {
    return begin().and_then([&] {
        auto& cost = pipeline.cost;
        const bool fixed = count_of(sides_of(pipeline.state.requiredThreadsPerThreadgroup)) > 0U;
        const auto work = pass.weight * static_cast<double>(lanes_of(extent, group, pipeline.state.threadExecutionWidth, fixed));
        const bool chosen = pass.group || fixed;
        const simd_ulong3 grain = chosen || simd_any(extent > group) ? group : simd_ulong3{pipeline.state.threadExecutionWidth, 1U, 1U};
        const simd_ulong3 cuts = (extent - 1U) / grain;
        const auto axis = std::ranges::max(std::views::indices(3UZ), {}, [&](std::size_t side) { return cuts[side]; });
        const bool strided = std::ranges::any_of(pass.arguments, [](const Argument& argument) static {
            return argument.value.visit(Overloaded{
                [](const Range& range) static { return range.stride > 0U; }, [](const std::vector<std::byte>&) static { return false; }, [](id<MTLAccelerationStructure>) static { return false; }
            });
        });
        const bool single = cuts[axis] == 0U;
        const bool parts = !pass.whole && !single && (pipeline.reads_origin || (strided && axis == 0U));
        const auto step = std::max(first_probe, probe_growth * cost.measured);
        const auto expected = expected_of(cost, work);
        const bool slow = expected > static_cast<double>(pace_.command);
        const bool probing = unsettled(cost, work);
        const bool oversized = probing ? work > step : slow;
        const auto refused = [&] {
            constexpr auto milliseconds = 1e3;
            const auto measure = probing ? std::format("is not measured yet and holds {:.0f} units of work where an unmeasured command takes {:.0f}", work, step)
                                         : std::format("takes about {:.2f} ms where the pace allows {:.2f} ms", milliseconds * expected, milliseconds * static_cast<double>(pace_.command));
            return failure(Cause::invalid,
                std::format("'{}' in groups of {} {}. It is not cut, as {}", pass.kernel.name, spelled(group), measure, pass.whole ? "it is marked whole" : "its kernel reads no tile origin"));
        };
        const auto split = [&] {
            simd_ulong3 first{};
            first[axis] = (cuts[axis] + 1U) / 2U * grain[axis];
            auto near = extent;
            near[axis] = first[axis];
            return divided(pass, pipeline, group, origin, near).and_then([&] { return divided(pass, pipeline, group, origin + first, extent - first); });
        };
        const auto encode = [&] { return frame_->dispatch(pass, pipeline, group, origin, extent); };
        return parts && (slow || oversized) ? split() : !single && oversized ? refused() : placed(cost, work, encode);
    });
}

auto Schedule::placed(Cost& cost, double work, std::invocable auto encode) -> std::expected<void, Failure> {
    const bool probing = unsettled(cost, work);
    const bool full = !frame_->shares.empty() && (probing || frame_->expected() + expected_of(cost, work) > static_cast<double>(pace_.command));
    return (full ? submit().and_then([&] { return begin(); }) : std::expected<void, Failure>{}).and_then(encode).and_then([&] {
        frame_->shares.push_back({.cost = &cost, .work = work});
        return probing ? submit(true) : std::expected<void, Failure>{};
    });
}

auto Schedule::alone(std::invocable auto encode) -> std::expected<void, Failure> {
    return submit().and_then([&] { return begin(); }).and_then(encode).and_then([&] { return submit(); });
}

// --- [COMMANDS] ------------------------------------------------------------------------

auto Schedule::claim() -> std::expected<void, Failure> {
    claimed_ = claimed_ || dispatch_semaphore_wait(machine_.turn_, after(static_cast<double>(pace_.patience))) == 0;
    return claimed_ ? std::expected<void, Failure>{} : failure(Cause::failed, std::format("another schedule of this machine kept its command open for {} s", pace_.patience));
}

auto Schedule::begin() -> std::expected<void, Failure> {
    const auto opened = [&] {
        dispatch_group_wait(machine_.resting_, DISPATCH_TIME_FOREVER);
        frame_ = machine_.frames_[machine_.begun_ % machine_.frames_.size()];
        frame_->fate = fate_;
        frame_->stored = 0U;
        frame_->touched.clear();
        [frame_->allocator reset];
        [frame_->commands beginCommandBufferWithAllocator:frame_->allocator];
        @autoreleasepool {
            frame_->encoder = [frame_->commands computeCommandEncoder];
        }
        [frame_->encoder barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageAll visibilityOptions:every_write];
        frame_->keep(frame_->constants);
        frame_->held.emplace_back(queue_);
        *fate_ = frame_->encoder != nil ? std::expected<void, Failure>{} : failure(Cause::out_of_memory, "command memory ran out");
        return *fate_;
    };
    return frame_ != nullptr ? *fate_ : claim().and_then([&] { return settle(machine_.endless_ ? 0UZ : Machine::overlapping); }).and_then(opened);
}

auto Schedule::submit(bool settled) -> std::expected<void, Failure> {
    const auto send = [&] {
        const auto frame = frame_;
        const id<MTL4CommandBuffer> commands = frame->commands;
        MTL4CommitOptions* const options = [MTL4CommitOptions new];
        [options addFeedbackHandler:^(id<MTL4CommitFeedback> feedback) {
            frame->seconds = feedback.GPUEndTime - feedback.GPUStartTime;
            frame->error = feedback.error;
            dispatch_semaphore_signal(frame->landed);
        }];
        [frame->encoder endEncoding];
        [frame->resident commit];
        [commands useResidencySet:frame->resident];
        [commands endCommandBuffer];
        frame_ = nullptr;
        [queue_ commit:&commands count:1U options:options];
        ++machine_.begun_;
        return release(settled || pace_.share < most_pace.share ? 0UZ : Machine::overlapping);
    };
    return frame_ != nullptr ? send() : std::expected<void, Failure>{};
}

auto Schedule::release(std::size_t remaining) -> std::expected<void, Failure> {
    const auto outcome = settle(remaining);
    claimed_ = false;
    dispatch_semaphore_signal(machine_.turn_);
    return outcome;
}

auto Schedule::settle(std::size_t remaining) -> std::expected<void, Failure> {
    const auto patience = static_cast<double>(pace_.patience);
    const auto land = [&](Machine::Frame& frame) {
        const auto allowed = static_cast<double>(pace_.command);
        const auto took = std::max(frame.seconds, clock_step);
        const auto expected = std::max(frame.expected(), clock_step);
        const bool telling = std::max(took, expected) > telling_share * allowed;
        const auto change = telling ? std::max(took / expected, std::midpoint(took / expected, 1.0)) : 1.0;
        const auto single_probe = frame.shares.size() == 1U && unsettled(*frame.shares.front().cost, frame.shares.front().work);
        struct Summary {
            double widest{};
            double total{};
            double expected{};
            std::size_t count{};
        };
<<<<<<< HEAD
        std::ranges::for_each(frame.shares | std::views::take(frame.error == nil ? std::ssize(frame.shares) : 0), learn);
||||||| d91c5baffa
        std::ranges::for_each(frame.shares | std::views::filter([&](const auto&) { return frame.error == nil; }), learn);
=======
        const auto grouped = std::ranges::fold_left(frame.shares, std::map<Cost*, Summary>{}, [](std::map<Cost*, Summary> map, const Machine::Frame::Share& share) static {
            auto& entry = map[share.cost];
            entry.widest = std::max(entry.widest, share.work);
            entry.total += share.work;
            entry.expected += expected_of(*share.cost, share.work);
            ++entry.count;
            return map;
        });
        const auto learn = [&](const auto& entry) {
            const auto& [cost, summary] = entry;
            const bool sub_wave = summary.widest < cost->measured && took <= allowed && change > 1.0;
            const auto share_took = grouped.size() == 1U ? took : took * (summary.expected / expected);
            const auto per_dispatch = share_took / static_cast<double>(summary.count);
            const auto next_floor = per_dispatch > cost->floor ? per_dispatch : std::midpoint(cost->floor, per_dispatch);
            const auto next_seconds = single_probe ? took / summary.total : took > allowed && summary.widest < cost->measured ? std::max(cost->seconds * change, per_dispatch / summary.widest) : cost->seconds * change;
            cost->floor = single_probe || took > allowed ? 0.0 : sub_wave ? next_floor : std::min(cost->floor, per_dispatch);
            cost->seconds = sub_wave ? cost->seconds : next_seconds;
            cost->measured = std::max(cost->measured, summary.widest);
        };
        std::ranges::for_each(grouped | std::views::filter([&](const auto&) { return frame.error == nil; }), learn);
>>>>>>> swarm-metal-swift-perf-60b666cb
        std::ranges::for_each(filled(frame.error), [&](NSError* error) { *frame.fate = failure(error, "the GPU stopped"); });
        machine_.refused_ = machine_.refused_ || std::ranges::contains(faults_of(frame.error), std::to_underlying(Fault::submissions_refused));
        const auto resting = machine_.resting_;
        dispatch_group_enter(resting);
        dispatch_after(after(std::min(took * (1.0 / static_cast<double>(pace_.share) - 1.0), patience)), dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0U), ^{
            dispatch_group_leave(resting);
        });
        ++machine_.landed_;
        const std::unique_lock counting{machine_.counting_};
        const auto& [longest, seconds, peak] = machine_.usage_;
        machine_.usage_ = {.longest = std::max(longest, took), .seconds = seconds + took, .peak = std::max(peak, frame.resident.allocatedSize)};
        frame.clear();
        return std::expected<void, Failure>{};
    };
    const auto pending = machine_.begun_ - machine_.landed_;
    return each(std::views::indices(pending - std::min(pending, remaining)), [&](std::size_t) -> std::expected<void, Failure> {
        auto& frame = *machine_.frames_[machine_.landed_ % machine_.frames_.size()];
        machine_.endless_ = dispatch_semaphore_wait(frame.landed, after(machine_.endless_ ? 0.0 : patience)) != 0;
        return machine_.endless_
                   ? failure(Cause::endless,
                         std::format("a command has not ended after {} s. Another program may hold the GPU. If the display stays frozen, only closing this process frees it", pace_.patience))
                   : land(frame);
    }).and_then([&] {
          return *fate_;
      }).and_then([&] { return machine_.refused_ ? failure(Cause::endless, "the system takes no more GPU work from this process after repeated faults") : std::expected<void, Failure>{}; });
}

}

#pragma clang assume_nonnull end
