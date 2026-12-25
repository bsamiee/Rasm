#include "graphics/scheduling/schedule.hpp"

#include <cmath>
#include <condition_variable>
#include <limits>
#include <numeric>
#include <tuple>

#include "graphics/scheduling/transients.hpp"
#include "graphics/shading/grid.h"

#pragma clang assume_nonnull begin

namespace graphics::scheduling {

namespace {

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

auto lasting(double seconds) -> std::chrono::steady_clock::duration { return std::chrono::duration_cast<std::chrono::steady_clock::duration>(std::chrono::duration<double>{seconds}); }

auto unsettled(const Cost& cost, double work) -> bool { return cost.measured < settled_probe && work > cost.measured; }

// --- [MEMORY]

auto contents_of(id<MTLBuffer> buffer) -> std::span<std::byte> {
#pragma clang unsafe_buffer_usage begin
    return {static_cast<std::byte*>(buffer.contents), buffer.length};
#pragma clang unsafe_buffer_usage end
}

auto root_of(id<MTLAllocation> allocation) -> id<MTLAllocation> {
    const id<MTLTexture> texture = [allocation respondsToSelector:@selector(parentTexture)] ? static_cast<id<MTLTexture>>(allocation) : nil;
    const id<MTLResource> parent = texture.parentTexture;
    const id<MTLResource> backing = parent != nil ? parent : texture.buffer;
    return backing != nil ? root_of(backing) : allocation;
}

auto accesses(const Pass& pass, const Pipeline& pipeline) -> std::vector<Access> {
    std::vector<Access> found{};
    std::ranges::for_each(std::views::indices(pass.textures.size()), [&](std::size_t index) {
        const id<MTLTexture> texture = pass.textures[index];
        texture != nil ? found.push_back({.resource = texture, .written = pipeline.written_textures.test(index)}) : void();
    });
    std::ranges::for_each(pass.arguments, [&](const Argument& argument) {
        argument.value.visit(Overloaded{
            [&](const Range& range) { found.push_back({.resource = range.buffer, .written = pipeline.written_buffers.test(argument.slot)}); },
            [](const Inlined&) static {},
            [&](id<MTLAccelerationStructure> structure) { found.push_back({.resource = structure, .written = false}); }
        });
    });
    found.append_range(pass.reached | std::views::transform([](id<MTLAllocation> resource) static { return Access{.resource = resource, .written = false}; }));
    pass.groups ? found.push_back({.resource = pass.groups->buffer, .written = false}) : void();
    return found;
}

// --- [GRIDS]

constexpr auto sides_of(MTLSize size) -> std::array<std::size_t, 3> { return {size.width, size.height, size.depth}; }

constexpr auto product(const std::array<std::size_t, 3>& sides) -> std::size_t { return sides[0] * sides[1] * sides[2]; }

constexpr auto corner_of(const std::array<std::size_t, 3>& origin) -> std::array<std::uint32_t, 3> {
    return {static_cast<std::uint32_t>(origin[0]), static_cast<std::uint32_t>(origin[1]), static_cast<std::uint32_t>(origin[2])};
}

auto group_of(const Pass& pass, id<MTLComputePipelineState> state) -> Outcome<MTLSize> {
    constexpr auto square = 8UZ;
    constexpr auto cube = 4UZ;
    const auto most = state.maxTotalThreadsPerThreadgroup;
    const auto lanes = state.threadExecutionWidth;
    const auto stated = state.requiredThreadsPerThreadgroup;
    const bool fixed = product(sides_of(stated)) > 0U;
    const auto solid = MTLSizeMake(square, std::clamp(most / square, 1UZ, square), std::clamp(most / (square * square), 1UZ, cube));
    const auto flat = MTLSizeMake(lanes, pass.grid.height > 1U ? std::clamp(most / lanes, 1UZ, square) : 1U, 1U);
    const auto wanted = pass.group.value_or(fixed ? stated : pass.grid.depth > 1U ? solid : flat);
    const auto threads = product(sides_of(wanted));
    const auto refused = [&](const std::string& reason) {
        return failure(Cause::invalid, std::format("'{}' wants groups of {} by {} by {}, {} threads, and {}", pass.kernel.name, wanted.width, wanted.height, wanted.depth, threads, reason));
    };
    return fixed && sides_of(wanted) != sides_of(stated) ? refused(std::format("its pipeline requires {} by {} by {}", stated.width, stated.height, stated.depth))
           : threads == 0U || threads > most             ? refused(std::format("its pipeline allows 1 to {}", most))
                                                         : Outcome<MTLSize>{wanted};
}

auto launch(auto encoder, id<MTLComputePipelineState> state, const std::array<std::size_t, 3>& extent, MTLSize group) -> void {
    const auto [width, height, depth] = extent;
    const auto groups = MTLSizeMake(aligned(width, group.width) / group.width, aligned(height, group.height) / group.height, aligned(depth, group.depth) / group.depth);
    product(sides_of(state.requiredThreadsPerThreadgroup)) > 0U ? [encoder dispatchThreadgroups:groups threadsPerThreadgroup:group]
                                                                : [encoder dispatchThreads:MTLSizeMake(width, height, depth) threadsPerThreadgroup:group];
}

}

// --- [MACHINE] -------------------------------------------------------------------------

struct Machine::Frame {
    struct Share {
        Cost* cost;
        double work;
    };

    id<MTL4CommandAllocator> allocator;
    id<MTL4CommandBuffer> commands;
    id<MTLResidencySet> resident;
    id<MTLBuffer> constants;
    dispatch_semaphore_t landed{dispatch_semaphore_create(0)};
    std::size_t stored{};
    std::vector<id> retained{};
    std::vector<std::shared_ptr<const void>> closures{};
    std::vector<Share> shares{};
    std::shared_ptr<Outcome<>> fate{};
    double seconds{};
    NSError* _Nullable error{};

    auto expected() const -> double {
        return std::ranges::fold_left(shares, 0.0, [](double held, const Share& share) static { return held + share.cost->seconds * share.work; });
    }

    auto charge(Cost& cost, double work) -> void {
        const auto found = std::ranges::find(shares, &cost, &Share::cost);
        found != shares.end() ? void(found->work += work) : shares.push_back({.cost = &cost, .work = work});
    }

    auto keep(id<MTLAllocation> allocation) -> void {
        [resident addAllocation:allocation];
        retained.push_back(allocation);
    }

    auto clear() -> void {
        [resident removeAllAllocations];
        [resident commit];
        retained.clear();
        closures.clear();
        shares.clear();
        fate.reset();
        error = nil;
        stored = 0U;
    }
};

auto Machine::open(std::unique_ptr<Pipelines> pipelines) -> Outcome<std::unique_ptr<Machine>> {
    const auto device = pipelines->device();
    const auto framed = [device](std::shared_ptr<Frame>& frame) -> Outcome<> {
        NSError* error = nil;
        const id<MTLResidencySet> resident = [device newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:&error];
        const id<MTL4CommandAllocator> allocator = [device newCommandAllocator];
        const id<MTL4CommandBuffer> commands = [device newCommandBuffer];
        const bool whole = resident != nil && allocator != nil && commands != nil;
        return !whole ? failure(error, "command memory ran out", Cause::out_of_memory) : buffer(device, constant_bytes, MTLResourceStorageModeShared).transform([&](id<MTLBuffer> constants) {
            frame = std::make_shared<Frame>(Frame{.allocator = allocator, .commands = commands, .resident = resident, .constants = constants});
        });
    };
    MTL4ArgumentTableDescriptor* const bindings = [MTL4ArgumentTableDescriptor new];
    bindings.maxBufferBindCount = buffer_slots;
    bindings.maxTextureBindCount = texture_slots;
    bindings.initializeBindings = YES;
    NSError* error = nil;
    const auto made = [device newArgumentTableWithDescriptor:bindings error:&error];
    std::array<std::shared_ptr<Frame>, frames> ring{};
    return required<id<MTL4ArgumentTable>>(made, error, "no argument table").and_then([&](id<MTL4ArgumentTable> table) {
        return each(ring, framed).transform([&] { return std::unique_ptr<Machine>{new Machine{std::move(pipelines), table, std::move(ring)}}; });
    });
}

auto Machine::usage() const -> Usage {
    const std::unique_lock counting{counting_};
    return usage_;
}

auto Machine::take_usage() -> Usage {
    const std::unique_lock counting{counting_};
    return std::exchange(usage_, Usage{});
}

// --- [LIFECYCLE] -----------------------------------------------------------------------

Schedule::Schedule(Machine& machine, id<MTL4CommandQueue> queue, scheduling_pace pace, std::stop_token stop)
    : machine_{machine}, recording_{machine.recording_, std::defer_lock}, queue_{queue}, pace_{paced(pace)}, stop_{std::move(stop)} {}

Schedule::~Schedule() {
    const auto discard = [this] {
        [encoder_ endEncoding];
        [frame_->commands endCommandBuffer];
        frame_->clear();
    };
    frame_ != nullptr ? discard() : void();
}

// --- [WORK] ----------------------------------------------------------------------------

auto Schedule::run(const Pass& pass) -> Outcome<> {
    const Region whole{.origin = sides_of(pass.origin), .extent = pass.groups ? std::array{1UZ, 1UZ, 1UZ} : sides_of(pass.grid)};
    const auto launched = [&](Pipeline* pipeline) {
        return group_of(pass, pipeline->state).and_then([&](MTLSize group) { return divided(pass, *pipeline, group, whole); });
    };
    const auto find = [&] {
        auto& pipelines = machine_.pipelines();
        const auto known = pipelines.known(pass.kernel);
        return known ? Outcome<Pipeline*>{&*known} : submit().and_then([&] { return pipelines.find(pass.kernel); });
    };
    bound_ = nullptr;
    return product(whole.extent) > 0U ? find().and_then(launched) : Outcome<>{};
}

auto Schedule::run(std::span<const Pass> passes) -> Outcome<> {
    auto& pipelines = machine_.pipelines();
    const bool ready = std::ranges::all_of(passes, [&](const Pass& pass) { return pipelines.known(pass.kernel).has_value(); });
    const auto prepared = [&] { return submit().and_then([&] { return pipelines.prepare(passes | std::views::transform(&Pass::kernel) | std::ranges::to<std::vector>()); }); };
    return (ready ? Outcome<>{} : prepared()).and_then([&] { return each(passes, [this](const Pass& pass) { return run(pass); }); });
}

auto Schedule::run(const Command& command) -> Outcome<> {
    return alone(command, [&]() -> Outcome<> {
        command.encode(encoder_);
        return {};
    });
}

auto Schedule::run(const Framework& framework) -> Outcome<> {
    return alone(framework, [&] {
        leave();
        framework.encode(frame_->commands);
        return enter();
    });
}

auto Schedule::copy(id<MTLTexture> from, id<MTLTexture> into) -> Outcome<> {
    return moved(into.allocatedSize,
        {.touched = {{.resource = from, .written = false}, {.resource = into, .written = true}}, .encode = [=](id<MTL4ComputeCommandEncoder> encoder) { [encoder copyFromTexture:from toTexture:into]; }});
}

auto Schedule::fill(Range range, std::uint8_t value) -> Outcome<> {
    const auto length = range.buffer.length - std::min<std::size_t>(range.offset, range.buffer.length);
    return length == 0U ? Outcome<>{} : moved(length, {.touched = {{.resource = range.buffer, .written = true}}, .encode = [=](id<MTL4ComputeCommandEncoder> encoder) {
        [encoder fillBuffer:range.buffer range:NSMakeRange(range.offset, length) value:value];
    }});
}

auto Schedule::map(id<MTLTexture> sparse, id<MTLHeap> _Nullable heap, std::span<const MTL4UpdateSparseTextureMappingOperation> tiles) -> Outcome<> {
    return submit().and_then([&] { return begin(); }).transform([&] {
        const id<MTLHeap> backing = heap;
        [queue_ updateTextureMappings:sparse heap:heap operations:tiles.data() count:tiles.size()];
        frame_->keep(sparse);
        backing != nil ? frame_->keep(backing) : void();
    });
}

auto Schedule::finish() -> Outcome<> {
    const auto outcome = frame_ != nullptr ? submit(true) : claim().and_then([&] { return release(0UZ); });
    std::ignore = machine_.pipelines().save();
    return outcome;
}

// --- [DIVISION] ------------------------------------------------------------------------

auto Schedule::divided(const Pass& pass, Pipeline& pipeline, MTLSize group, const Region& region) -> Outcome<> {
    return begin().and_then([&] {
        auto& cost = pass.groups ? pipeline.indirect : pipeline.direct;
        const auto work = pass.weight * static_cast<double>(product(region.extent));
        const auto grains = sides_of(group);
        const auto cuts = std::array{(region.extent[0] - 1U) / grains[0], (region.extent[1] - 1U) / grains[1], (region.extent[2] - 1U) / grains[2]};
        const auto axis = static_cast<std::size_t>(std::ranges::distance(cuts.begin(), std::ranges::max_element(cuts)));
        const bool strided = std::ranges::any_of(pass.arguments, [](const Argument& argument) static {
            return argument.value.visit(Overloaded{[](const Range& range) static { return range.stride > 0U; }, [](const auto&) static { return false; }});
        });
        const bool parts = !pass.whole && (pipeline.reads_origin || strided) && cuts[axis] > 0U;
        const bool excessive = cost.seconds * work > static_cast<double>(pace_.command) || (unsettled(cost, work) && work > std::max(first_probe, probe_growth * cost.measured));
        const auto split = [&] {
            const auto first = (cuts[axis] + 1U) / 2U * grains[axis];
            auto near = region;
            auto far = region;
            near.extent[axis] = first;
            far.origin[axis] += first;
            far.extent[axis] -= first;
            return divided(pass, pipeline, group, near).and_then([&] { return divided(pass, pipeline, group, far); });
        };
        return parts && excessive ? split() : placed(cost, work, [&] { return encode(pass, pipeline, group, region); });
    });
}

auto Schedule::placed(Cost& cost, double work, std::invocable auto encode) -> Outcome<> {
    const bool probing = unsettled(cost, work);
    const bool full = !frame_->shares.empty() && (probing || frame_->expected() + cost.seconds * work > static_cast<double>(pace_.command));
    return (full ? submit().and_then([&] { return begin(); }) : Outcome<>{}).and_then(encode).and_then([&] {
        frame_->charge(cost, work);
        return probing ? submit(true) : Outcome<>{};
    });
}

auto Schedule::alone(const auto& work, std::invocable auto encode) -> Outcome<> {
    return submit().and_then([&] { return begin(); }).and_then([&] {
        order(work.touched);
        frame_->closures.push_back(std::make_shared<std::remove_cvref_t<decltype(work)>>(work));
        return std::invoke(encode);
    }).and_then([&] { return submit(); });
}

auto Schedule::moved(std::size_t bytes, const Command& command) -> Outcome<> {
    return begin().and_then([&] {
        return placed(machine_.moving_, static_cast<double>(bytes), [&]() -> Outcome<> {
            order(command.touched);
            command.encode(encoder_);
            return {};
        });
    });
}

// --- [ENCODING] ------------------------------------------------------------------------

auto Schedule::memory(const Access& access) -> Memory {
    const auto root = root_of(access.resource);
    const id<MTLResource> resource = [root respondsToSelector:@selector(heap)] ? static_cast<id<MTLResource>>(root) : nil;
    const id<MTLHeap> heap = resource.heap;
    const bool aliasable = heap != nil && heap.type == MTLHeapTypePlacement;
    const auto start = aliasable ? resource.heapOffset : 0UZ;
    const auto end = aliasable ? start + resource.allocatedSize : heap != nil ? 0UZ : std::numeric_limits<std::size_t>::max();
    return {.owner = heap != nil ? static_cast<id<MTLAllocation>>(heap) : root, .resource = root, .begin = start, .end = end, .written = access.written};
}

auto Schedule::order(std::span<const Access> touched) -> void {
    const auto used = touched | std::views::transform(memory) | std::ranges::to<std::vector>();
    const auto met = [&](auto conflicts) {
        return std::ranges::any_of(touched_, [&](const Memory& prior) { return std::ranges::any_of(used, [&](const Memory& next) { return (prior.written || next.written) && conflicts(prior, next); }); });
    };
    const bool aliased = met([](const Memory& prior, const Memory& next) static { return prior.resource != next.resource && prior.owner == next.owner && prior.begin < next.end && next.begin < prior.end; });
    const bool repeated = met([](const Memory& prior, const Memory& next) static { return prior.resource == next.resource; });
    const auto separate = [&] {
        [encoder_ barrierAfterEncoderStages:work_stages beforeEncoderStages:work_stages visibilityOptions:aliased ? every_write : MTL4VisibilityOptions{MTL4VisibilityOptionDevice}];
        touched_.clear();
    };
    aliased || repeated ? separate() : void();
    std::ranges::for_each(std::views::zip(touched, used), [this](const auto& pair) {
        const auto& [access, held] = pair;
        frame_->keep(held.owner);
        frame_->retained.push_back(access.resource);
    });
    touched_.append_range(used);
}

auto Schedule::store(std::span<const std::byte> held) -> Outcome<MTLGPUAddress> {
    auto& frame = *frame_;
    const bool fits = frame.stored + held.size() <= frame.constants.length;
    const auto grown = [&] {
        return buffer(machine_.device(), std::max(aligned(held.size(), constant_alignment), constant_bytes), MTLResourceStorageModeShared).transform([&](id<MTLBuffer> made) {
            frame.keep(made);
            frame.constants = made;
            frame.stored = 0U;
        });
    };
    return (fits ? Outcome<>{} : grown()).transform([&] {
        const auto start = std::exchange(frame.stored, frame.stored + aligned(held.size(), constant_alignment));
        std::ranges::copy(held, contents_of(frame.constants).subspan(start).begin());
        return frame.constants.gpuAddress + start;
    });
}

auto Schedule::bind(const Pass& pass, Pipeline& pipeline) -> Outcome<> {
    const auto table = machine_.table_;
    std::bitset<buffer_slots> slots{};
    order(accesses(pass, pipeline));
    frame_->keep(pipeline.state);
    const auto count = pass.textures.size();
    std::ranges::for_each(std::views::indices(std::max(count, std::exchange(machine_.bound_textures_, count))),
        [&](std::size_t index) { [table setTexture:index < count ? pass.textures[index].gpuResourceID : MTLResourceID{} atIndex:index]; });
    return each(pass.arguments, [&](const Argument& argument) {
        slots.set(argument.slot);
        return argument.value.visit<Outcome<>>(Overloaded{
            [&](const Range& range) { return laid_out(pass.kernel, pipeline, argument.slot, range.layout); },
            [&](const Inlined& inlined) {
                return laid_out(pass.kernel, pipeline, argument.slot, inlined.layout, inlined.bytes.size()).and_then([&] { return store(inlined.bytes); }).transform([&](MTLGPUAddress address) {
                    [table setAddress:address atIndex:argument.slot];
                });
            },
            [&](id<MTLAccelerationStructure> structure) {
                [table setResource:structure.gpuResourceID atBufferIndex:argument.slot];
                return Outcome<>{};
            }
        });
    }).transform([&] {
        const auto stale = std::exchange(machine_.bound_buffers_, slots) & ~slots;
        std::ranges::for_each(std::views::indices(buffer_slots) | std::views::filter([stale](std::size_t slot) { return stale.test(slot); }), [&](std::size_t slot) { [table setAddress:0U atIndex:slot]; });
        [encoder_ setArgumentTable:table];
        [encoder_ setComputePipelineState:pipeline.state];
        pass.scratch > 0U ? [encoder_ setThreadgroupMemoryLength:aligned(pass.scratch, constant_alignment) atIndex:0U] : void();
        bound_ = &pass;
    });
}

auto Schedule::encode(const Pass& pass, Pipeline& pipeline, MTLSize group, const Region& region) -> Outcome<> {
    const auto corner = corner_of(region.origin);
    return (bound_ == &pass ? Outcome<>{} : bind(pass, pipeline)).and_then([&] { return store(std::as_bytes(std::span{corner})); }).transform([&](MTLGPUAddress origin) {
        const auto table = machine_.table_;
        const auto address_of = [](const Range& range, std::size_t first) static { return range.buffer.gpuAddress + range.offset + range.stride * first; };
        [table setAddress:origin atIndex:grid_origin_slot];
        std::ranges::for_each(pass.arguments, [&](const Argument& argument) {
            argument.value.visit(Overloaded{[&](const Range& range) { [table setAddress:address_of(range, region.origin[0]) atIndex:argument.slot]; }, [](const auto&) static {}});
        });
        pass.groups ? [encoder_ dispatchThreadgroupsWithIndirectBuffer:address_of(*pass.groups, 0U) threadsPerThreadgroup:group] : launch(encoder_, pipeline.state, region.extent, group);
    });
}

// --- [COMMANDS] ------------------------------------------------------------------------

auto Schedule::claim() -> Outcome<> {
    const auto claimed = [&] {
        const auto patience = lasting(static_cast<double>(pace_.patience));
        const std::unique_lock<std::timed_mutex> turn{machine_.turn_, patience};
        return turn.owns_lock() && recording_.try_lock_for(patience);
    };
    return recording_.owns_lock() || claimed() ? Outcome<>{} : failure(Cause::failed, std::format("another schedule of this machine kept its command open for {} s", pace_.patience));
}

auto Schedule::rest() -> Outcome<> {
    std::mutex still{};
    std::condition_variable_any woken{};
    std::unique_lock<std::mutex> resting{still};
    const bool stopped = woken.wait_until(resting, stop_, machine_.rested_, [this] { return stop_.stop_requested(); });
    return stopped ? failure(Cause::failed, "the caller stopped this work") : Outcome<>{};
}

auto Schedule::begin() -> Outcome<> {
    const auto opened = [&] {
        frame_ = machine_.ring_[machine_.begun_ % Machine::frames];
        [frame_->allocator reset];
        [frame_->commands beginCommandBufferWithAllocator:frame_->allocator];
        frame_->keep(frame_->constants);
        return enter();
    };
    return frame_ != nullptr ? *fate_ : claim().and_then([&] { return settle(machine_.endless_ ? 0UZ : Machine::frames - 1U); }).and_then([&] { return rest(); }).and_then(opened);
}

auto Schedule::enter() -> Outcome<> {
    @autoreleasepool {
        encoder_ = [frame_->commands computeCommandEncoder];
    }
    [encoder_ barrierAfterQueueStages:MTLStageAll beforeStages:work_stages visibilityOptions:every_write];
    touched_.clear();
    bound_ = nullptr;
    encoder_ != nil ? void() : void(*fate_ = failure(Cause::out_of_memory, "command memory ran out"));
    return *fate_;
}

auto Schedule::leave() -> void {
    [encoder_ barrierAfterStages:MTLStageAll beforeQueueStages:MTLStageAll visibilityOptions:every_write];
    [encoder_ endEncoding];
    encoder_ = nil;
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
        frame->retained.append_range(std::array<id, 2>{queue_, machine_.table_});
        frame->fate = fate_;
        leave();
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
    recording_.unlock();
    return outcome;
}

auto Schedule::settle(std::size_t remaining) -> Outcome<> {
    const auto pending = machine_.begun_ - machine_.landed_;
    return each(std::views::indices(pending - std::min(pending, remaining)), [&](std::size_t) -> Outcome<> {
        auto& frame = *machine_.ring_[machine_.landed_ % Machine::frames];
        const auto patience = machine_.endless_ ? 0.0 : static_cast<double>(pace_.patience) * static_cast<double>(NSEC_PER_SEC);
        machine_.endless_ = dispatch_semaphore_wait(frame.landed, dispatch_time(DISPATCH_TIME_NOW, static_cast<std::int64_t>(patience))) != 0;
        machine_.endless_ ? void() : land(frame);
        return machine_.endless_ ? failure(Cause::endless, std::format("a command has not ended after {} s. Another program may hold the GPU. If the display stays frozen, only closing this process frees it", pace_.patience)) : Outcome<>{};
    }).and_then([&] { return *fate_; });
}

auto Schedule::land(Machine::Frame& frame) -> void {
    const auto took = std::max(frame.seconds, clock_step);
    const auto expected = std::max(frame.expected(), clock_step);
    const bool sound = frame.error == nil;
    const bool telling = std::max(took, expected) > telling_share * static_cast<double>(pace_.command);
    const auto change = telling ? std::max(took / expected, std::midpoint(took / expected, 1.0)) : 1.0;
    const auto learned = [&](const Machine::Frame::Share& share) {
        auto& [seconds, measured] = *share.cost;
        seconds = frame.shares.size() == 1U && unsettled(*share.cost, share.work) ? took / share.work : seconds * change;
        measured = std::max(measured, share.work);
    };
    sound ? void(std::ranges::for_each(frame.shares, learned)) : void(*frame.fate = failure(frame.error, "the GPU stopped"));
    machine_.rested_ = std::chrono::steady_clock::now() + lasting(std::min(took * (1.0 / static_cast<double>(pace_.share) - 1.0), static_cast<double>(pace_.patience)));
    {
        const std::unique_lock counting{machine_.counting_};
        auto& [longest, seconds, peak] = machine_.usage_;
        longest = std::max(longest, took);
        seconds += took;
        peak = std::max(peak, frame.resident.allocatedSize);
    }
    frame.clear();
    ++machine_.landed_;
}

// --- [HOST_ENCODERS] -------------------------------------------------------------------

auto encode(const Pass& pass, Pipelines& pipelines, id<MTLComputeCommandEncoder> encoder) -> Outcome<> {
    return pipelines.find(pass.kernel).and_then([&](Pipeline* pipeline) {
        return each(pass.arguments, [&](const Argument& argument) {
            return argument.value.visit<Outcome<>>(Overloaded{
                [&](const Range& range) { return laid_out(pass.kernel, *pipeline, argument.slot, range.layout); },
                [&](const Inlined& inlined) { return laid_out(pass.kernel, *pipeline, argument.slot, inlined.layout, inlined.bytes.size()); },
                [](id<MTLAccelerationStructure>) static { return Outcome<>{}; }
            });
        }).and_then([&] { return group_of(pass, pipeline->state); }).transform([&](MTLSize group) {
            const auto corner = corner_of(sides_of(pass.origin));
            const auto extent = sides_of(pass.grid);
            const auto launched = [&] { launch(encoder, pipeline->state, extent, group); };
            [encoder setComputePipelineState:pipeline->state];
            std::ranges::for_each(std::views::indices(pass.textures.size()), [&](std::size_t index) { [encoder setTexture:pass.textures[index] atIndex:index]; });
            std::ranges::for_each(pass.arguments, [&](const Argument& argument) {
                argument.value.visit(Overloaded{
                    [&](const Range& range) { [encoder setBuffer:range.buffer offset:range.offset + range.stride * pass.origin.width atIndex:argument.slot]; },
                    [&](const Inlined& inlined) { [encoder setBytes:inlined.bytes.data() length:inlined.bytes.size() atIndex:argument.slot]; },
                    [&](id<MTLAccelerationStructure> structure) { [encoder setAccelerationStructure:structure atBufferIndex:argument.slot]; }
                });
            });
            [encoder setBytes:corner.data() length:sizeof corner atIndex:grid_origin_slot];
            pass.scratch > 0U ? [encoder setThreadgroupMemoryLength:aligned(pass.scratch, constant_alignment) atIndex:0U] : void();
            std::ranges::for_each(pass.reached, [&](id<MTLAllocation> resource) {
                [resource conformsToProtocol:@protocol(MTLHeap)] ? [encoder useHeap:static_cast<id<MTLHeap>>(resource)] : [encoder useResource:static_cast<id<MTLResource>>(resource) usage:MTLResourceUsageRead];
            });
            pass.groups                 ? [encoder dispatchThreadgroupsWithIndirectBuffer:pass.groups->buffer indirectBufferOffset:pass.groups->offset threadsPerThreadgroup:group]
            : product(extent) > 0U ? launched()
                                        : void();
        });
    });
}

}

#pragma clang assume_nonnull end
