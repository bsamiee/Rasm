#include "graphics/scheduling/schedule.hpp"

#include <cmath>
#include <cstring>
#include <numeric>
#include <thread>

#include "graphics/shading/grid.h"

#pragma clang assume_nonnull begin

namespace graphics::scheduling {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto buffer_slots = 31UZ;
constexpr auto texture_slots = 128UZ;
constexpr auto constant_bytes = 1UZ << 18U;
constexpr auto constant_alignment = 16UZ;
constexpr auto scratch_alignment = 16UZ;
constexpr auto first_probe = 1024.0;
constexpr auto probe_growth = 8.0;
constexpr auto settled_probe = 262144.0;
constexpr MTLStages work_stages = MTLStageDispatch | MTLStageBlit | MTLStageAccelerationStructure;

// --- [TYPES] ---------------------------------------------------------------------------

struct Landing {
    dispatch_semaphore_t landed{dispatch_semaphore_create(0)};
    double seconds{};
    NSError* _Nullable error{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto nonempty(MTLSize size) -> bool { return size.width > 0U && size.height > 0U && size.depth > 0U; }

auto root_of(id<MTLAllocation> allocation) -> id<MTLAllocation> {
    const id<MTLTexture> texture = [allocation conformsToProtocol:@protocol(MTLTexture)] ? static_cast<id<MTLTexture>>(allocation) : nil;
    const id<MTLResource> backing = texture.parentTexture != nil ? texture.parentTexture : texture.buffer;
    return backing != nil ? root_of(backing) : allocation;
}

auto resource_of(id<MTLAllocation> allocation) -> id<MTLResource> _Nullable { return [allocation conformsToProtocol:@protocol(MTLResource)] ? static_cast<id<MTLResource>>(allocation) : nil; }

auto owner_of(id<MTLAllocation> root) -> id<MTLAllocation> {
    const id<MTLHeap> heap = resource_of(root).heap;
    return heap != nil ? static_cast<id<MTLAllocation>>(heap) : root;
}

constexpr auto sides_of(MTLSize size) -> std::array<std::size_t, 3> { return {size.width, size.height, size.depth}; }

auto address_of(const Range& range, std::size_t first) -> MTLGPUAddress { return range.buffer.gpuAddress + range.offset + range.stride * first; }

auto group_of(const Pass& pass, id<MTLComputePipelineState> state) -> MTLSize {
    constexpr auto cube = 4UZ;
    constexpr auto square = 8UZ;
    const auto most = state.maxTotalThreadsPerThreadgroup;
    const auto lanes = state.threadExecutionWidth;
    const auto solid = MTLSizeMake(square, square, std::clamp(most / (square * square), 1UZ, cube));
    const auto flat = MTLSizeMake(lanes, pass.grid.height > 1U ? std::clamp(most / lanes, 1UZ, square) : 1U, 1U);
    const auto required = state.requiredThreadsPerThreadgroup;
    return nonempty(required) ? required : pass.group.value_or(pass.grid.depth > 1U ? solid : flat);
}

constexpr auto threads_of(std::span<const std::size_t, 3> extent) -> double { return std::ranges::fold_left(extent, 1.0, std::multiplies<double>{}); }

auto launch(auto encoder, const Pass& pass, id<MTLComputePipelineState> state, MTLSize extent, MTLSize group) -> void {
    const auto groups = MTLSizeMake(aligned(extent.width, group.width) / group.width, aligned(extent.height, group.height) / group.height, aligned(extent.depth, group.depth) / group.depth);
    pass.scratch > 0U ? [encoder setThreadgroupMemoryLength:aligned(pass.scratch, scratch_alignment) atIndex:0U] : void();
    nonempty(state.requiredThreadsPerThreadgroup) ? [encoder dispatchThreadgroups:groups threadsPerThreadgroup:group] : [encoder dispatchThreads:extent threadsPerThreadgroup:group];
}

constexpr auto corner_of(std::span<const std::size_t, 3> origin) -> std::array<std::uint32_t, 3> {
    return {static_cast<std::uint32_t>(origin[0]), static_cast<std::uint32_t>(origin[1]), static_cast<std::uint32_t>(origin[2])};
}

}

// --- [MACHINE] -------------------------------------------------------------------------

struct Machine::Frame {
    id<MTL4CommandAllocator> allocator;
    id<MTL4CommandBuffer> commands;
    id<MTLResidencySet> resident;
    id<MTLBuffer> constants;
    std::vector<id> retained{};
    std::size_t stored{};
    std::shared_ptr<Landing> landing{};
    double expected{};
    std::optional<std::pair<Pipeline*, double>> probe{};
};

auto Machine::open(std::unique_ptr<Pipelines> pipelines) -> Outcome<std::unique_ptr<Machine>> {
    const auto device = pipelines->device();
    const auto framed = [device]() -> Outcome<std::shared_ptr<Frame>> {
        NSError* error = nil;
        const id<MTLResidencySet> resident = [device newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:&error];
        const Frame made{
            .allocator = [device newCommandAllocator], .commands = [device newCommandBuffer], .resident = resident, .constants = [device newBufferWithLength:constant_bytes options:MTLResourceStorageModeShared]
        };
        const bool whole = made.allocator != nil && made.commands != nil && made.resident != nil && made.constants != nil;
        return whole ? Outcome<std::shared_ptr<Frame>>{std::make_shared<Frame>(made)} : failure(error, "command memory ran out", Cause::out_of_memory);
    };
    MTL4ArgumentTableDescriptor* const bindings = [MTL4ArgumentTableDescriptor new];
    bindings.maxBufferBindCount = buffer_slots;
    bindings.maxTextureBindCount = texture_slots;
    bindings.initializeBindings = YES;
    NSError* error = nil;
    std::array<std::shared_ptr<Frame>, frames> ring{};
    return required([device newArgumentTableWithDescriptor:bindings error:&error], error, "no argument table").and_then([&](id<MTL4ArgumentTable> table) {
        return each(ring, [&](std::shared_ptr<Frame>& frame) -> Outcome<> { return framed().transform([&](std::shared_ptr<Frame> made) { frame = std::move(made); }); }).transform([&] {
            return std::unique_ptr<Machine>{new Machine{std::move(pipelines), table, std::move(ring)}};
        });
    });
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

Schedule::~Schedule() {
    [encoder_ endEncoding];
    frame_ != nullptr ? [frame_->commands endCommandBuffer] : void();
}

auto Schedule::run(const Pass& pass) -> Outcome<> {
    return nonempty(pass.grid) ? machine_.pipelines_->find(pass.kernel).and_then([&](Pipeline* pipeline) { return divided(pass, *pipeline, {.origin = sides_of(pass.origin), .extent = sides_of(pass.grid)}); }) : Outcome<>{};
}

auto Schedule::run(const Command& command) -> Outcome<> {
    return opened().transform([&] {
        ordered(command.touched);
        command.encode(encoder_);
    });
}

auto Schedule::copy(id<MTLTexture> from, id<MTLTexture> into) -> Outcome<> {
    return run(Command{.touched = {{.resource = from, .written = false}, {.resource = into, .written = true}}, .encode = [=](id<MTL4ComputeCommandEncoder> encoder) { [encoder copyFromTexture:from toTexture:into]; }});
}

auto Schedule::fill(Range range, std::uint8_t value) -> Outcome<> {
    return run(Command{.touched = {{.resource = range.buffer, .written = true}}, .encode = [=](id<MTL4ComputeCommandEncoder> encoder) {
                           [encoder fillBuffer:range.buffer range:NSMakeRange(range.offset, range.buffer.length - range.offset) value:value];
                       }});
}

auto Schedule::map(id<MTLTexture> sparse, id<MTLHeap> _Nullable heap, std::span<const MTL4UpdateSparseTextureMappingOperation> tiles) -> Outcome<> {
    return submit().transform([&] { [queue_ updateTextureMappings:sparse heap:heap operations:tiles.data() count:tiles.size()]; });
}

auto Schedule::finish() -> Outcome<> {
    return submit().and_then([&] { return settle(0UZ); });
}

// --- [DIVISION] ------------------------------------------------------------------------

auto Schedule::divided(const Pass& pass, Pipeline& pipeline, Region region) -> Outcome<> {
    const auto threads = threads_of(region.extent);
    const auto cost = pipeline.seconds_per_thread * machine_.strain_ * threads;
    const bool probing = pipeline.measured < settled_probe && threads > pipeline.measured;
    const bool excessive = cost > static_cast<double>(pace_.command) || (probing && threads > std::max(first_probe, probe_growth * pipeline.measured));
    const auto group = group_of(pass, pipeline.state);
    const auto grains = sides_of(group);
    const auto cuts = std::array{pass.scratch == 0U ? (region.extent[0] - 1U) / grains[0] : 0U, (region.extent[1] - 1U) / grains[1], (region.extent[2] - 1U) / grains[2]};
    const auto axis = static_cast<std::size_t>(std::ranges::distance(cuts.begin(), std::ranges::max_element(cuts)));
    const auto split = [&] {
        const auto first = (cuts[axis] + 1U) / 2U * grains[axis];
        auto near = region;
        auto far = region;
        near.extent[axis] = first;
        far.origin[axis] += first;
        far.extent[axis] -= first;
        return divided(pass, pipeline, near).and_then([&] { return divided(pass, pipeline, far); });
    };
    return excessive && !pass.whole && !pass.groups && cuts[axis] > 0U ? split() : placed(pass, pipeline, region, group, cost, probing);
}

auto Schedule::placed(const Pass& pass, Pipeline& pipeline, Region region, MTLSize group, double cost, bool probing) -> Outcome<> {
    const bool full = probing || expected_ + cost > static_cast<double>(pace_.command);
    return (full ? submit() : Outcome<>{}).and_then([&] { return encode(pass, pipeline, region, group); }).and_then([&] {
        expected_ += cost;
        return probing ? submit(Probe{.pipeline = &pipeline, .threads = threads_of(region.extent)}) : Outcome<>{};
    });
}

// --- [ENCODING] ------------------------------------------------------------------------

auto Schedule::memory(const Access& access) -> Memory {
    const auto root = root_of(access.resource);
    const id<MTLResource> resource = resource_of(root);
    const bool placed = resource.heap.type == MTLHeapTypePlacement;
    const auto begin = placed ? resource.heapOffset : 0UZ;
    const auto end = placed ? begin + resource.allocatedSize : std::numeric_limits<std::size_t>::max();
    return {.owner = (__bridge const void*)owner_of(root), .begin = begin, .end = end, .resource = (__bridge const void*)root, .written = access.written};
}

auto Schedule::accesses(const Pass& pass, const Pipeline& pipeline) -> std::vector<Access> {
    const auto writes = [&](MTLBindingType type, std::size_t index) { return pipeline.written.contains(Slot{.type = type, .index = index}); };
    std::vector<Access> found{};
    std::ranges::for_each(std::views::indices(pass.textures.size()), [&](std::size_t index) {
        const id<MTLTexture> texture = pass.textures[index];
        texture != nil ? found.push_back({.resource = texture, .written = writes(MTLBindingTypeTexture, index)}) : void();
    });
    std::ranges::for_each(pass.arguments, [&](const Argument& argument) {
        argument.value.visit(Overloaded{
            [&](const Range& range) { found.push_back({.resource = range.buffer, .written = writes(MTLBindingTypeBuffer, argument.slot)}); },
            [](const std::vector<std::byte>&) static {},
            [&](id<MTLAccelerationStructure> structure) { found.push_back({.resource = structure, .written = false}); }
        });
    });
    found.append_range(pass.reached | std::views::transform([](id<MTLAllocation> resource) static { return Access{.resource = resource, .written = false}; }));
    std::ranges::for_each(pass.groups, [&](const Range& groups) { found.push_back({.resource = groups.buffer, .written = false}); });
    return found;
}

auto Schedule::ordered(std::span<const Access> touched) -> void {
    const auto used = touched | std::views::transform(memory) | std::ranges::to<std::vector>();
    const auto conflicts = [](const Memory& prior, const Memory& next) static { return (prior.written || next.written) && prior.owner == next.owner && prior.begin < next.end && next.begin < prior.end; };
    const auto met = [&](auto test) { return std::ranges::any_of(touched_, [&](const Memory& prior) { return std::ranges::any_of(used, [&](const Memory& next) { return conflicts(prior, next) && test(prior, next); }); }); };
    const auto separate = [&] {
        const bool aliased = met([](const Memory& prior, const Memory& next) static { return prior.resource != next.resource; });
        [encoder_ barrierAfterEncoderStages:work_stages beforeEncoderStages:work_stages visibilityOptions:MTL4VisibilityOptionDevice | (aliased ? MTL4VisibilityOptionResourceAlias : MTL4VisibilityOptionNone)];
        touched_.clear();
    };
    met([](const Memory&, const Memory&) static { return true; }) ? separate() : void();
    touched_.append_range(used);
    std::ranges::for_each(touched, [&](const Access& access) {
        [frame_->resident addAllocation:owner_of(root_of(access.resource))];
        frame_->retained.push_back(access.resource);
    });
}

auto Schedule::stored(std::span<const std::byte> bytes) -> MTLGPUAddress {
    const auto start = std::exchange(frame_->stored, frame_->stored + aligned(bytes.size(), constant_alignment));
    std::memcpy(static_cast<std::byte*>(frame_->constants.contents) + start, bytes.data(), bytes.size());
    return frame_->constants.gpuAddress + start;
}

auto Schedule::encode(const Pass& pass, const Pipeline& pipeline, Region region, MTLSize group) -> Outcome<> {
    const auto corner = corner_of(region.origin);
    const auto needed = std::ranges::fold_left(pass.arguments, aligned(sizeof corner, constant_alignment), [](std::size_t held, const Argument& argument) static {
        const auto* const inlined = std::get_if<std::vector<std::byte>>(&argument.value);
        return held + (inlined != nullptr ? aligned(inlined->size(), constant_alignment) : 0U);
    });
    const auto write = [&] {
        const auto table = machine_.table_;
        ordered(accesses(pass, pipeline));
        [frame_->resident addAllocation:pipeline.state];
        std::ranges::for_each(std::views::indices(pass.textures.size()), [&](std::size_t index) { [table setTexture:pass.textures[index].gpuResourceID atIndex:index]; });
        std::ranges::for_each(pass.arguments, [&](const Argument& argument) {
            argument.value.visit(Overloaded{
                [&](const Range& range) { [table setAddress:address_of(range, region.origin[0]) atIndex:argument.slot]; },
                [&](const std::vector<std::byte>& inlined) { [table setAddress:stored(inlined) atIndex:argument.slot]; },
                [&](id<MTLAccelerationStructure> structure) { [table setResource:structure.gpuResourceID atBufferIndex:argument.slot]; }
            });
        });
        [table setAddress:stored(std::as_bytes(std::span{corner})) atIndex:grid_origin_slot];
        [encoder_ setArgumentTable:table];
        [encoder_ setComputePipelineState:pipeline.state];
        pass.groups ? [encoder_ dispatchThreadgroupsWithIndirectBuffer:address_of(*pass.groups, 0U) threadsPerThreadgroup:group] : launch(encoder_, pass, pipeline.state, MTLSizeMake(region.extent[0], region.extent[1], region.extent[2]), group);
    };
    const bool crowded = frame_ != nullptr && frame_->stored + needed > constant_bytes;
    return needed > constant_bytes ? failure(Cause::invalid, std::format("'{}' takes {} bytes of constants, more than {}", pass.kernel.name, needed, constant_bytes))
                                   : (crowded ? submit() : Outcome<>{}).and_then([&] { return opened(); }).transform(write);
}

// --- [COMMANDS] ------------------------------------------------------------------------

auto Schedule::opened() -> Outcome<> {
    const auto begin = [&] {
        frame_ = machine_.ring_[machine_.begun_ % Machine::frames];
        std::this_thread::sleep_until(machine_.rested_);
        [frame_->allocator reset];
        [frame_->resident removeAllAllocations];
        [frame_->resident addAllocation:frame_->constants];
        frame_->retained.clear();
        frame_->stored = 0U;
        [frame_->commands beginCommandBufferWithAllocator:frame_->allocator];
        encoder_ = [frame_->commands computeCommandEncoder];
        [encoder_ barrierAfterQueueStages:MTLStageAll beforeStages:work_stages visibilityOptions:MTL4VisibilityOptionDevice];
    };
    return frame_ != nullptr ? Outcome<>{} : settle(machine_.endless_ ? 0UZ : Machine::frames - 1U).transform(begin);
}

auto Schedule::submit(std::optional<Probe> probe) -> Outcome<> {
    const auto send = [&] {
        const auto frame = std::exchange(frame_, nullptr);
        [encoder_ barrierAfterStages:work_stages beforeQueueStages:MTLStageAll visibilityOptions:MTL4VisibilityOptionDevice];
        [std::exchange(encoder_, nil) endEncoding];
        [frame->resident commit];
        [frame->commands useResidencySet:frame->resident];
        [frame->commands endCommandBuffer];
        frame->landing = std::make_shared<Landing>();
        frame->expected = std::exchange(expected_, 0.0);
        frame->probe = probe.transform([](const Probe& held) static { return std::pair{held.pipeline, held.threads}; });
        touched_.clear();
        frame->retained.append_range(std::array<id, 2>{queue_, machine_.table_});
        MTL4CommitOptions* const options = [MTL4CommitOptions new];
        [options addFeedbackHandler:^(id<MTL4CommitFeedback> feedback) {
          const auto landing = frame->landing;
          landing->seconds = feedback.GPUEndTime - feedback.GPUStartTime;
          landing->error = feedback.error;
          dispatch_semaphore_signal(landing->landed);
        }];
        const id<MTL4CommandBuffer> commands = frame->commands;
        [queue_ commit:&commands count:1U options:options];
        ++machine_.begun_;
        return settle(probe || pace_.share < 1.0F ? 0UZ : 1UZ);
    };
    return frame_ != nullptr ? send() : Outcome<>{};
}

auto Schedule::settle(std::size_t remaining) -> Outcome<> {
    const auto pending = machine_.begun_ - machine_.landed_;
    return each(std::views::indices(pending - std::min(pending, remaining)), [&](std::size_t) -> Outcome<> {
        const auto& frame = *machine_.ring_[machine_.landed_ % Machine::frames];
        const auto seconds = machine_.endless_ ? 0.0 : static_cast<double>(pace_.patience);
        const auto patience = dispatch_time(DISPATCH_TIME_NOW, static_cast<std::int64_t>(seconds * static_cast<double>(NSEC_PER_SEC)));
        const auto landed = [&]() -> Outcome<> {
            const auto took = frame.landing->seconds;
            const bool sound = frame.landing->error == nil;
            const auto learned = [&](const std::pair<Pipeline*, double>& probe) {
                probe.first->seconds_per_thread = took / probe.second / machine_.strain_;
                probe.first->measured = probe.second;
            };
            const bool telling = sound && !frame.probe && frame.expected > static_cast<double>(pace_.command) / 4.0;
            const auto adjusted = machine_.strain_ * took / std::max(frame.expected, 1e-9);
            sound ? void(std::ranges::for_each(frame.probe, learned)) : void();
            machine_.strain_ = telling ? std::clamp(std::max(adjusted, std::midpoint(machine_.strain_, adjusted)), 0.25, 64.0) : machine_.strain_;
            machine_.usage_ = {.longest = std::max(machine_.usage_.longest, took), .seconds = machine_.usage_.seconds + took};
            machine_.rested_ = std::chrono::steady_clock::now() + std::chrono::duration_cast<std::chrono::steady_clock::duration>(std::chrono::duration<double>{took * (1.0 / static_cast<double>(pace_.share) - 1.0)});
            ++machine_.landed_;
            return sound ? Outcome<>{} : failure(frame.landing->error, "the GPU stopped");
        };
        machine_.endless_ = dispatch_semaphore_wait(frame.landing->landed, patience) != 0;
        return machine_.endless_ ? failure(Cause::endless, std::format("a command runs past {} s, which nothing can stop. Close this process to free the display", pace_.patience)) : landed();
    });
}

// --- [HOST_ENCODERS] -------------------------------------------------------------------

auto encode(const Pass& pass, Pipelines& pipelines, id<MTLComputeCommandEncoder> encoder) -> Outcome<> {
    return pipelines.find(pass.kernel).transform([&](Pipeline* pipeline) {
        const auto corner = corner_of(sides_of(pass.origin));
        [encoder setComputePipelineState:pipeline->state];
        std::ranges::for_each(std::views::indices(pass.textures.size()), [&](std::size_t index) { [encoder setTexture:pass.textures[index] atIndex:index]; });
        std::ranges::for_each(pass.arguments, [&](const Argument& argument) {
            argument.value.visit(Overloaded{
                [&](const Range& range) { [encoder setBuffer:range.buffer offset:range.offset + range.stride * pass.origin.width atIndex:argument.slot]; },
                [&](const std::vector<std::byte>& inlined) { [encoder setBytes:inlined.data() length:inlined.size() atIndex:argument.slot]; },
                [&](id<MTLAccelerationStructure> structure) { [encoder setAccelerationStructure:structure atBufferIndex:argument.slot]; }
            });
        });
        [encoder setBytes:corner.data() length:sizeof corner atIndex:grid_origin_slot];
        std::ranges::for_each(pass.reached, [&](id<MTLResource> resource) { [encoder useResource:resource usage:MTLResourceUsageRead]; });
        const auto group = group_of(pass, pipeline->state);
        pass.groups ? [encoder dispatchThreadgroupsWithIndirectBuffer:pass.groups->buffer indirectBufferOffset:pass.groups->offset threadsPerThreadgroup:group] : launch(encoder, pass, pipeline->state, pass.grid, group);
    });
}

}

#pragma clang assume_nonnull end
