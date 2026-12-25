#include "graphics/scheduling/schedule.hpp"

#include <any>
#include <cmath>
#include <limits>
#include <numeric>
#include <thread>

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
constexpr auto first_probe = 1024.0;
constexpr auto probe_growth = 8.0;
constexpr auto settled_probe = 262144.0;
constexpr auto telling_share = 0.25;
constexpr auto clock_step = 1e-7;
constexpr MTLStages work_stages = MTLStageDispatch | MTLStageBlit | MTLStageAccelerationStructure;
constexpr MTL4VisibilityOptions every_write = MTL4VisibilityOptionDevice | MTL4VisibilityOptionResourceAlias;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto within(float value, float least, float most) -> float { return std::fmin(std::fmax(value, least), most); }

auto paced(scheduling_pace pace) -> scheduling_pace {
    const auto& given = pace.command > 0.0F ? pace : scheduling_pace_shared;
    return {.command = within(given.command, 0.0F, 0.1F), .share = within(given.share, 0.05F, 1.0F), .patience = within(given.patience, 0.1F, 60.0F)};
}

auto after(double seconds) -> dispatch_time_t { return dispatch_time(DISPATCH_TIME_NOW, static_cast<std::int64_t>(seconds * static_cast<double>(NSEC_PER_SEC))); }

auto unsettled(const Cost& cost, double work) -> bool { return cost.measured < settled_probe && work > cost.measured; }

// --- [MEMORY]

auto root_of(id<MTLAllocation> allocation) -> id<MTLAllocation> {
    const id<MTLTexture> texture = [allocation respondsToSelector:@selector(parentTexture)] ? static_cast<id<MTLTexture>>(allocation) : nil;
    const id<MTLResource> parent = texture.parentTexture;
    const id<MTLResource> backing = parent != nil ? parent : texture.buffer;
    return backing != nil ? root_of(backing) : allocation;
}

auto memory_of(const Access& access) -> Memory {
    const auto root = root_of(access.resource);
    const id<MTLResource> resource = [root respondsToSelector:@selector(heap)] ? static_cast<id<MTLResource>>(root) : nil;
    const id<MTLHeap> heap = resource.heap;
    const auto start = resource.heapOffset;
    return heap == nil                         ? Memory{.allocation = root, .owner = root, .written = access.written}
           : heap.type != MTLHeapTypePlacement ? Memory{.allocation = heap, .owner = root, .written = access.written}
                                               : Memory{.allocation = heap, .owner = heap, .begin = start, .end = start + resource.allocatedSize, .visibility = every_write, .written = access.written};
}

auto conflicts(const Memory& prior, const Memory& next) -> bool { return (prior.written || next.written) && prior.owner == next.owner && prior.begin < next.end && next.begin < prior.end; }

// --- [GRIDS]

auto sides_of(MTLSize size) -> simd_ulong3 { return {size.width, size.height, size.depth}; }

auto count_of(simd_ulong3 sides) -> std::size_t { return sides.x * sides.y * sides.z; }

auto group_of(const Pass& pass, id<MTLComputePipelineState> state) -> Outcome<simd_ulong3> {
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
    const auto limit = fixed ? std::format("requires {} by {} by {}", stated.x, stated.y, stated.z) : std::format("allows 1 to {}", most);
    return allowed ? Outcome<simd_ulong3>{wanted}
                   : failure(Cause::invalid, std::format("'{}' wants groups of {} by {} by {}, {} threads, and its pipeline {}", pass.kernel.name, wanted.x, wanted.y, wanted.z, threads, limit));
}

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
    std::map<Cost*, double> shares{};
    std::shared_ptr<Outcome<>> fate{};
    double seconds{};
    NSError* _Nullable error{};

    auto expected() const -> double {
        return std::ranges::fold_left(shares, 0.0, [](double seconds, const auto& share) static { return seconds + share.first->seconds * share.second; });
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

    auto store(std::span<const std::byte> bytes) -> Outcome<MTLGPUAddress> {
        const auto length = aligned(bytes.size(), constant_alignment);
        const auto grown = [&] {
            return buffer(constants.device, std::max(length, constant_bytes), MTLResourceStorageModeShared).transform([&](id<MTLBuffer> made) {
                keep(made);
                constants = made;
                stored = 0U;
            });
        };
        return (stored + length <= constants.length ? Outcome<>{} : grown()).transform([&] {
            const auto start = std::exchange(stored, stored + length);
#pragma clang unsafe_buffer_usage begin
            std::ranges::copy(bytes, static_cast<std::byte*>(constants.contents) + start);
#pragma clang unsafe_buffer_usage end
            return constants.gpuAddress + start;
        });
    }

    auto order(std::span<const Access> accesses) -> void {
        const auto used = accesses | std::views::transform(memory_of) | std::ranges::to<std::vector>();
        const auto visibility = std::ranges::fold_left(used, MTL4VisibilityOptions{MTL4VisibilityOptionNone}, [&](MTL4VisibilityOptions options, const Memory& next) {
            return std::ranges::any_of(touched, [&](const Memory& prior) { return conflicts(prior, next); }) ? options | next.visibility : options;
        });
        const auto separate = [&] {
            [encoder barrierAfterEncoderStages:work_stages beforeEncoderStages:work_stages visibilityOptions:visibility];
            touched.clear();
        };
        visibility != MTL4VisibilityOptionNone ? separate() : void();
        std::ranges::for_each(used, [&](const Memory& memory) { keep(memory.allocation); });
        held.append_range(accesses | std::views::transform(&Access::resource));
        touched.append_range(used);
    }

    auto dispatch(const Pass& pass, const Pipeline& pipeline, simd_ulong3 group, simd_ulong3 origin, simd_ulong3 extent) -> Outcome<> {
        std::vector<Access> accesses{};
        const auto touch = [&](id<MTLAllocation> _Nullable resource, bool written) { resource != nil ? accesses.push_back({.resource = resource, .written = written}) : void(); };
        std::ranges::for_each(std::views::indices(texture_slots), [&](std::size_t slot) {
            const id<MTLTexture> texture = slot < pass.textures.size() ? pass.textures[slot] : nil;
            [table setTexture:texture.gpuResourceID atIndex:slot];
            touch(texture, pipeline.written_textures.test(slot));
        });
        std::ranges::for_each(std::views::indices(buffer_slots), [&](std::size_t slot) { [table setAddress:0U atIndex:slot]; });
        std::ranges::for_each(pass.reached, [&](id<MTLAllocation> resource) { touch(resource, false); });
        return each(pass.arguments, [&](const Argument& argument) {
            const auto address = [&](MTLGPUAddress place) { [table setAddress:place atIndex:argument.slot]; };
            return argument.value.visit<Outcome<>>(Overloaded{
                [&](const Range& range) {
                    touch(range.buffer, pipeline.written_buffers.test(argument.slot));
                    address(range.buffer.gpuAddress + range.offset + range.stride * origin.x);
                    return Outcome<>{};
                },
                [&](const std::vector<std::byte>& inlined) { return store(inlined).transform(address); },
                [&](id<MTLAccelerationStructure> structure) {
                    touch(structure, false);
                    [table setResource:structure.gpuResourceID atBufferIndex:argument.slot];
                    return Outcome<>{};
                }
            });
        }).and_then([&] {
              return store(bytes(simd_uint(origin)));
          }).transform([&](MTLGPUAddress place) {
            const bool fixed = count_of(sides_of(pipeline.state.requiredThreadsPerThreadgroup)) > 0U;
            const auto threads = fixed ? (extent + group - 1U) / group * group : extent;
            [table setAddress:place atIndex:grid_origin_slot];
            order(accesses);
            keep(pipeline.state);
            [encoder setArgumentTable:table];
            [encoder setComputePipelineState:pipeline.state];
            pass.scratch > 0U ? [encoder setThreadgroupMemoryLength:aligned(pass.scratch, constant_alignment) atIndex:0U] : void();
            [encoder dispatchThreads:MTLSizeMake(threads.x, threads.y, threads.z) threadsPerThreadgroup:MTLSizeMake(group.x, group.y, group.z)];
        });
    }
};

// --- [MACHINE] -------------------------------------------------------------------------

auto Machine::open(std::unique_ptr<Pipelines> pipelines) -> Outcome<std::unique_ptr<Machine>> {
    const auto device = pipelines->device();
    MTL4ArgumentTableDescriptor* const slots = [MTL4ArgumentTableDescriptor new];
    slots.maxBufferBindCount = buffer_slots;
    slots.maxTextureBindCount = texture_slots;
    std::unique_ptr<Machine> made{new Machine{std::move(pipelines)}};
    return each(made->frames_, [&](std::shared_ptr<Frame>& frame) -> Outcome<> {
        NSError* error = nil;
        const id<MTL4CommandAllocator> allocator = [device newCommandAllocator];
        const id<MTL4CommandBuffer> commands = [device newCommandBuffer];
        const id<MTLResidencySet> resident = [device newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:&error];
        const id<MTL4ArgumentTable> table = [device newArgumentTableWithDescriptor:slots error:&error];
        const id<MTLBuffer> constants = [device newBufferWithLength:constant_bytes options:MTLResourceStorageModeShared];
        frame = std::make_shared<Frame>(Frame{.allocator = allocator, .commands = commands, .resident = resident, .table = table, .constants = constants});
        const bool whole = allocator != nil && commands != nil && resident != nil && table != nil && constants != nil;
        return whole ? Outcome<>{} : failure(error, "command memory ran out", Cause::out_of_memory);
    }).transform([&] { return std::move(made); });
}

auto Machine::usage() const -> Usage {
    const std::unique_lock counting{counting_};
    return usage_;
}

// --- [LIFECYCLE] -----------------------------------------------------------------------

Schedule::Schedule(Machine& machine, id<MTL4CommandQueue> queue, scheduling_pace pace)
    : machine_{machine}, queue_{queue}, pace_{paced(pace)} {}

Schedule::~Schedule() {
    const auto discard = [this] {
        [frame_->encoder endEncoding];
        [frame_->commands endCommandBuffer];
        frame_->clear();
    };
    frame_ != nullptr ? discard() : void();
    claimed_ ? void(dispatch_semaphore_signal(machine_.turn_)) : void();
}

// --- [WORK] ----------------------------------------------------------------------------

auto Schedule::run(const Pass& pass) -> Outcome<> { return run(std::span{&pass, 1UZ}); }

auto Schedule::run(std::span<const Pass> passes) -> Outcome<> {
    auto& pipelines = machine_.pipelines();
    auto filled = passes | std::views::filter([](const Pass& pass) static { return count_of(sides_of(pass.grid)) > 0U; });
    const bool ready = std::ranges::all_of(filled, [&](const Pass& pass) { return pipelines.known(pass.kernel).has_value(); });
    const auto prepared = [&] { return submit().and_then([&] { return pipelines.prepare(filled | std::views::transform(&Pass::kernel) | std::ranges::to<std::vector>()); }); };
    return (ready ? Outcome<>{} : prepared()).and_then([&] {
        return each(filled, [&](const Pass& pass) {
            auto& pipeline = *pipelines.known(pass.kernel);
            return group_of(pass, pipeline.state).and_then([&](simd_ulong3 group) { return divided(pass, pipeline, group, sides_of(pass.origin), sides_of(pass.grid)); });
        });
    });
}

auto Schedule::run(const Command& command) -> Outcome<> {
    return alone(command, [&] { command.encode(frame_->encoder); });
}

auto Schedule::run(const Framework& framework) -> Outcome<> {
    return alone(framework, [&] {
        [std::exchange(frame_->encoder, nil) endEncoding];
        framework.encode(frame_->commands);
    });
}

auto Schedule::copy(id<MTLTexture> from, id<MTLTexture> into) -> Outcome<> {
    return moved(into.allocatedSize, {.touched = {{.resource = from, .written = false}, {.resource = into, .written = true}}, .encode = [=](id<MTL4ComputeCommandEncoder> encoder) {
                                          [encoder copyFromTexture:from toTexture:into];
                                      }});
}

auto Schedule::fill(Range range, std::uint8_t value) -> Outcome<> {
    const auto length = range.buffer.length - std::min<std::size_t>(range.offset, range.buffer.length);
    return length == 0U ? Outcome<>{} : moved(length, {.touched = {{.resource = range.buffer, .written = true}}, .encode = [=](id<MTL4ComputeCommandEncoder> encoder) {
                                                           [encoder fillBuffer:range.buffer range:NSMakeRange(range.offset, length) value:value];
                                                       }});
}

auto Schedule::finish() -> Outcome<> {
    const auto outcome = frame_ != nullptr ? submit(true) : claim().and_then([&] { return release(0UZ); });
    std::ignore = machine_.pipelines().save();
    return outcome;
}

// --- [DIVISION] ------------------------------------------------------------------------

auto Schedule::divided(const Pass& pass, Pipeline& pipeline, simd_ulong3 group, simd_ulong3 origin, simd_ulong3 extent) -> Outcome<> {
    return begin().and_then([&] {
        auto& cost = pipeline.cost;
        const auto work = pass.weight * static_cast<double>(count_of(extent));
        const simd_ulong3 cuts = (extent - 1U) / group;
        const auto axis = std::ranges::max(std::views::indices(3UZ), {}, [&](std::size_t side) { return cuts[side]; });
        const bool strided = std::ranges::any_of(pass.arguments, [](const Argument& argument) static {
            const auto* const range = std::get_if<Range>(&argument.value);
            return range != nullptr && range->stride > 0U;
        });
        const bool parts = !pass.whole && (pipeline.reads_origin || strided) && cuts[axis] > 0U;
        const bool excessive = cost.seconds * work > static_cast<double>(pace_.command) || (unsettled(cost, work) && work > std::max(first_probe, probe_growth * cost.measured));
        const auto split = [&] {
            simd_ulong3 step{};
            step[axis] = (cuts[axis] + 1U) / 2U * group[axis];
            auto near = extent;
            near[axis] = step[axis];
            return divided(pass, pipeline, group, origin, near).and_then([&] { return divided(pass, pipeline, group, origin + step, extent - step); });
        };
        return parts && excessive ? split() : placed(cost, work, [&] { return frame_->dispatch(pass, pipeline, group, origin, extent); });
    });
}

auto Schedule::placed(Cost& cost, double work, std::invocable auto encode) -> Outcome<> {
    const bool probing = unsettled(cost, work);
    const bool full = !frame_->shares.empty() && (probing || frame_->expected() + cost.seconds * work > static_cast<double>(pace_.command));
    return (full ? submit().and_then([&] { return begin(); }) : Outcome<>{}).and_then(encode).and_then([&] {
        frame_->shares[&cost] += work;
        return probing ? submit(true) : Outcome<>{};
    });
}

auto Schedule::moved(std::size_t bytes, const Command& command) -> Outcome<> {
    return begin().and_then([&] {
        return placed(machine_.moving_, static_cast<double>(bytes), [&]() -> Outcome<> {
            frame_->order(command.touched);
            command.encode(frame_->encoder);
            return {};
        });
    });
}

auto Schedule::alone(const auto& work, std::invocable auto encode) -> Outcome<> {
    return submit().and_then([&] { return begin(); }).and_then([&] {
        frame_->order(work.touched);
        frame_->held.emplace_back(work);
        encode();
        return submit();
    });
}

// --- [COMMANDS] ------------------------------------------------------------------------

auto Schedule::claim() -> Outcome<> {
    claimed_ = claimed_ || dispatch_semaphore_wait(machine_.turn_, after(static_cast<double>(pace_.patience))) == 0;
    return claimed_ ? Outcome<>{} : failure(Cause::failed, std::format("another schedule of this machine kept its command open for {} s", pace_.patience));
}

auto Schedule::begin() -> Outcome<> {
    const auto opened = [&] {
        std::this_thread::sleep_until(machine_.rested_);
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
        *fate_ = frame_->encoder != nil ? Outcome<>{} : failure(Cause::out_of_memory, "command memory ran out");
        return *fate_;
    };
    return frame_ != nullptr ? *fate_ : claim().and_then([&] { return settle(machine_.endless_ ? 0UZ : 1UZ); }).and_then(opened);
}

auto Schedule::submit(bool settled) -> Outcome<> {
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
        return release(settled || pace_.share < 1.0F ? 0UZ : 1UZ);
    };
    return frame_ != nullptr ? send() : Outcome<>{};
}

// --- [LANDING] -------------------------------------------------------------------------

auto Schedule::release(std::size_t remaining) -> Outcome<> {
    const auto outcome = settle(remaining);
    claimed_ = false;
    dispatch_semaphore_signal(machine_.turn_);
    return outcome;
}

auto Schedule::settle(std::size_t remaining) -> Outcome<> {
    const auto pending = machine_.begun_ - machine_.landed_;
    return each(std::views::indices(pending - std::min(pending, remaining)), [&](std::size_t) -> Outcome<> {
        auto& frame = *machine_.frames_[machine_.landed_ % machine_.frames_.size()];
        machine_.endless_ = dispatch_semaphore_wait(frame.landed, after(machine_.endless_ ? 0.0 : static_cast<double>(pace_.patience))) != 0;
        machine_.endless_ ? void() : land(frame);
        return machine_.endless_
                   ? failure(Cause::endless,
                         std::format("a command has not ended after {} s. Another program may hold the GPU. If the display stays frozen, only closing this process frees it", pace_.patience))
                   : Outcome<>{};
    }).and_then([&] { return *fate_; });
}

auto Schedule::land(Machine::Frame& frame) -> void {
    const auto took = std::max(frame.seconds, clock_step);
    const auto expected = std::max(frame.expected(), clock_step);
    const bool telling = std::max(took, expected) > telling_share * static_cast<double>(pace_.command);
    const auto change = telling ? std::max(took / expected, std::midpoint(took / expected, 1.0)) : 1.0;
    const auto learned = [&](const auto& share) {
        const auto& [cost, work] = share;
        cost->seconds = frame.shares.size() == 1U && unsettled(*cost, work) ? took / work : cost->seconds * change;
        cost->measured = std::max(cost->measured, work);
    };
    frame.error == nil ? void(std::ranges::for_each(frame.shares, learned)) : void(*frame.fate = failure(frame.error, "the GPU stopped"));
    const std::chrono::duration<double> rest{std::min(took * (1.0 / static_cast<double>(pace_.share) - 1.0), static_cast<double>(pace_.patience))};
    machine_.rested_ = std::chrono::steady_clock::now() + std::chrono::duration_cast<std::chrono::steady_clock::duration>(rest);
    ++machine_.landed_;
    const std::unique_lock counting{machine_.counting_};
    const auto& [longest, seconds, peak] = machine_.usage_;
    machine_.usage_ = {.longest = std::max(longest, took), .seconds = seconds + took, .peak = std::max(peak, frame.resident.allocatedSize)};
    frame.clear();
}

}

#pragma clang assume_nonnull end
