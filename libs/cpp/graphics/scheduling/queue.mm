#include "queue.hpp"

#include <algorithm>
#include <array>
#include <atomic>
#include <bit>
#include <cstdint>
#include <format>
#include <functional>
#include <mutex>
#include <ranges>
#include <variant>
#include <vector>

#include "data/outcomes/overloaded.hpp"
#include "data/outcomes/traversal.hpp"
#include "encoding.hpp"
#include "schedule.hpp"

#pragma clang assume_nonnull begin

namespace graphics::scheduling {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto timed_spans = 64UZ;

// --- [TYPES] ---------------------------------------------------------------------------

class Stopwatch {
public:
    explicit Stopwatch(id<MTLDevice> device)
        : period_{1.0 / static_cast<double>([device queryTimestampFrequency])} {
        MTL4CounterHeapDescriptor* const entries = [MTL4CounterHeapDescriptor new];
        entries.type = MTL4CounterHeapTypeTimestamp;
        entries.count = timed_spans * 2U;
        heap_ = [device newCounterHeapWithDescriptor:entries error:nil];
        const auto held = [](id<MTLCounterSet> set, NSUInteger, BOOL*) -> BOOL { return [set.name isEqualToString:MTLCommonCounterSetTimestamp]; };
        const auto found = [device.counterSets indexOfObjectPassingTest:held];
        MTLCounterSampleBufferDescriptor* const samples = [MTLCounterSampleBufferDescriptor new];
        samples.counterSet = found != NSNotFound ? device.counterSets[found] : nil;
        samples.storageMode = MTLStorageModeShared;
        samples.sampleCount = timed_spans * 2U;
        samples_ = found != NSNotFound && [device supportsCounterSampling:MTLCounterSamplingPointAtStageBoundary] ? [device newCounterSampleBufferWithDescriptor:samples error:nil] : nil;
    }

    auto heap() const -> id<MTL4CounterHeap> _Nullable { return heap_; }

    auto samples() const -> id<MTLCounterSampleBuffer> _Nullable { return samples_; }

    auto take() -> std::optional<NSUInteger> {
        const auto full = ~0ULL;
        const auto prior = data::outcomes::iterate(taken_.load(std::memory_order_relaxed), [&](std::uint64_t held) {
            auto seen = held;
            return held == full || taken_.compare_exchange_weak(seen, held | (held + 1U), std::memory_order_acquire) ? std::nullopt : std::optional{seen};
        });
        const auto first = static_cast<NSUInteger>(std::countr_one(prior)) * 2U;
        const auto cleared = [&] {
            [heap_ invalidateCounterRange:NSMakeRange(first, 2U)];
            return std::optional{first};
        };
        return prior == full ? std::nullopt : cleared();
    }

    auto give(NSUInteger first) -> void { taken_.fetch_and(~(1ULL << (first / 2U)), std::memory_order_release); }

    auto elapsed(NSData* _Nullable resolved) const -> std::optional<double> {
        std::array<std::uint64_t, 2> stamps{};
        [resolved getBytes:&stamps length:sizeof stamps];
        const auto [start, end] = stamps;
        return start != 0U && start != MTLCounterErrorValue && end != MTLCounterErrorValue && end > start ? std::optional{static_cast<double>(end - start) * period_} : std::nullopt;
    }

private:
    double period_;
    id<MTL4CounterHeap> _Nullable heap_{};
    id<MTLCounterSampleBuffer> _Nullable samples_{};
    std::atomic<std::uint64_t> taken_{};
};

static_assert(sizeof(MTL4TimestampHeapEntry) == sizeof(std::uint64_t) && sizeof(MTLCounterResultTimestamp) == sizeof(std::uint64_t));

struct Lent_buffer {
    NSMutableSet<id<MTLAllocation>>* resources{[NSMutableSet new]};
    std::vector<Pipeline> drawn{};
    Workloads workloads{};
    std::optional<NSUInteger> span{};
};

}

struct Queue::State {
    struct Lending {
        Stopwatch stopwatch;
        id<MTLFence> _Nullable fence;
        std::mutex lock{};
        std::vector<std::unique_ptr<Command_slot>> free{};

        explicit Lending(id<MTLDevice> device)
            : stopwatch{device}, fence{[device newFence]} {}
    };

    id<MTL4CommandQueue> queue;
    std::unique_ptr<Machine> machine;
    scheduling_memory memory;
    std::shared_ptr<Lending> lending;
};

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LIBRARIES]

auto loaded(id<MTLDevice> device, const scheduling_shaders& shaders) -> std::expected<id<MTLLibrary>, Failure> {
    const auto file = [&] {
        NSError* error = nil;
        const auto located = data::outcomes::borrowed(shaders.path).transform([](const char& first) static { return std::string{&first}; }).value_or(std::string{});
        NSString* const path = @(located.c_str());
        return required<id<MTLLibrary>>([device newLibraryWithURL:[NSURL fileURLWithPath:path] error:&error], error, text(path), Cause::missing);
    };
    const auto held = [&] {
        NSError* error = nil;
        const dispatch_data_t contents = dispatch_data_create(static_cast<const void*>(shaders.bytes), shaders.size, nullptr, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
        return required<id<MTLLibrary>>([device newLibraryWithData:contents error:&error], error, "a shader library held in memory", Cause::missing);
    };
    return shaders.path != nullptr ? file() : held();
}

// --- [METAL_4]

auto record(Command_slot& slot, Pipelines& pipelines, const std::shared_ptr<Timing>& transfers, bool whole, std::size_t index, const Step& step) -> std::expected<void, Failure> {
    const auto refused = [](std::string message) { return std::expected<void, Failure>{failure(Cause::unsupported, std::move(message))}; };
    const auto moved = [&](const Transfer& transfer) {
        std::ranges::for_each(transfer.whole(), [&](NSRange part) {
            slot.order(storages(transfer.touched, index));
            transfer.encode(slot.encoder, part);
            slot.workloads.add(transfers, static_cast<double>(transfer.bytes));
        });
    };
    const auto dispatched = [&](const Pass& pass) {
        const auto& pipeline = *pipelines.known(pass.kernel);
        const auto extent = extent_of(pass);
        return threadgroup_size(pass, pipeline).and_then([&](simd_ulong3 group) {
            return slot.dispatch(pass, pipeline, storages(accesses_of(pass, pipeline), index), group, grid_dimensions(pass.origin), extent).transform([&] {
                slot.workloads.add(pipeline.timing(pass.workload), dispatch_work(pipeline.state(), group, extent, pass.weight));
            });
        });
    };
    const auto drawn = [&](const Drawing& drawing) {
        const auto extent = extent_of(drawing);
        return slot.draw(pipelines, drawing, storages(accesses_of(drawing), index), extent).transform([&] { slot.workloads.add(timing_of(pipelines, drawing), work_of(drawing, extent)); });
    };
    return step.visit<std::expected<void, Failure>>(data::outcomes::Overloaded{
        [&](const Pass& pass) { return nonempty(pass) ? dispatched(pass) : std::expected<void, Failure>{}; },
        [&](const Fill& fill) { return transfer_of(fill).transform(moved); },
        [&](const Copy& copy) { return transfer_of(copy).transform(moved); },
        [&](const Command& command) -> std::expected<void, Failure> {
            slot.order(storages(command.touched, index));
            slot.encodings.emplace_back(std::bind_front(command.encode, slot.encoder))();
            return {};
        },
        [&](const Framework& framework) {
            return whole ? slot.lend(framework, storages(framework.touched, index)) : refused("work of another framework takes a command buffer, never an open encoder");
        },
        [&](const Mapping&) { return refused("sparse tiles change on the queue, between command buffers"); },
        [&](const Drawing& drawing) { return whole ? drawn(drawing) : refused("a draw takes a command buffer, never an open encoder"); }
    });
}

// --- [METAL_3]

enum class Kind : std::uint8_t { pass, transfer, drawing, lent };

auto kind_of(const Step& step) -> Kind {
    return step.visit<Kind>(data::outcomes::Overloaded{
        [](const Pass&) static { return Kind::pass; },
        [](const data::outcomes::One_of<Fill, Copy> auto&) static { return Kind::transfer; },
        [](const Drawing&) static { return Kind::drawing; },
        [](const data::outcomes::One_of<Command, Framework, Mapping> auto&) static { return Kind::lent; }
    });
}

auto sampled(auto attachment, const Stopwatch& stopwatch, std::optional<NSUInteger> start, std::optional<NSUInteger> end) -> void {
    attachment.sampleBuffer = start || end ? stopwatch.samples() : nil;
    attachment.startOfEncoderSampleIndex = start.value_or(MTLCounterDontSample);
    attachment.endOfEncoderSampleIndex = end.value_or(MTLCounterDontSample);
}

auto moved(std::span<const Step> steps, id<MTLBlitCommandEncoder> encoder, NSMutableSet<id<MTLAllocation>>* retained) -> std::expected<void, Failure> {
    const auto encode = [&](const Transfer& transfer) {
        std::ranges::for_each(transfer.touched, [&](const Access& access) { [retained addObject:access.resource]; });
        std::ranges::for_each(transfer.whole(), [&](NSRange part) { transfer.encode(encoder, part); });
    };
    const std::expected<void, Failure> untouched{};
    return data::outcomes::each(steps, [&](const Step& step) {
        return step.visit<std::expected<void, Failure>>(data::outcomes::Overloaded{
            [&](const Fill& fill) { return transfer_of(fill).transform(encode); },
            [&](const Copy& copy) { return transfer_of(copy).transform(encode); },
            [&](const data::outcomes::One_of<Pass, Command, Framework, Mapping, Drawing> auto&) { return untouched; }
        });
    });
}

}

// --- [OPENING] -------------------------------------------------------------------------

auto Queue::open(id<MTL4CommandQueue> queue, const Opening& opening) -> std::expected<std::shared_ptr<Queue>, Failure> {
    const id<MTLDevice> device = queue.device;
    return Pipelines::open(device, opening.archives, opening.layout)
        .and_then([&](std::unique_ptr<Pipelines> pipelines) {
            return data::outcomes::each(opening.shaders, [&](const scheduling_shaders& shaders) {
                return loaded(device, shaders).and_then([&](id<MTLLibrary> library) { return pipelines->add(library); });
            }).and_then([&] {
                  return data::outcomes::each(opening.libraries, [&](id<MTLLibrary> library) { return pipelines->add(library); });
              }).and_then([&] { return Machine::open(std::move(pipelines)); });
        })
        .transform([&](std::unique_ptr<Machine> machine) {
            return std::make_shared<Queue>(
                std::make_shared<State>(State{.queue = queue, .machine = std::move(machine), .memory = opening.memory, .lending = std::make_shared<State::Lending>(device)}));
        });
}

auto Queue::device() const -> id<MTLDevice> { return state_->machine->device(); }

auto Queue::compiler() const -> id<MTL4Compiler> { return state_->machine->pipelines().compiler(); }

auto Queue::memory() const -> Memory { return {device(), state_->memory}; }

auto Queue::usage() const -> scheduling_usage { return state_->machine->usage(); }

auto Queue::library(const std::string& function) const -> id<MTLLibrary> _Nullable { return state_->machine->pipelines().library(function); }

auto Queue::add(const scheduling_shaders& shaders) const -> std::expected<id<MTLLibrary>, Failure> { return loaded(device(), shaders); }

// --- [PIPELINES] -----------------------------------------------------------------------

auto Queue::begin(std::span<const Kernel> kernels) const -> void { state_->machine->pipelines().begin(kernels); }

auto Queue::built(const Kernel& kernel) const -> std::optional<Built> {
    auto exact = kernel;
    exact.omitted.reset();
    return std::as_const(state_->machine->pipelines()).known(exact).transform([](const Pipeline& found) static { return Built{.took = found.built()}; });
}

auto Queue::prepare(std::span<const Kernel> kernels, std::optional<const std::uint32_t&> cancelled) const -> std::expected<void, Failure> {
    return state_->machine->pipelines().prepare(kernels, cancelled);
}

auto Queue::pipeline(const Kernel& kernel) const -> std::expected<id<MTLComputePipelineState>, Failure> {
    return valid({{.holds = !kernel.raster, .reason = "a draw has no compute pipeline"}})
        .and_then([&] { return state_->machine->pipelines().find(kernel); })
        .transform([](const Pipeline& found) static { return found.state(); });
}

auto Queue::demand(std::span<const Step> steps) const -> std::expected<Demand, Failure> { return scheduling::demand(state_->machine->pipelines(), state_->machine->transfer_cost_, steps); }

auto Queue::prepare(std::span<const Step> steps, const Submission& submission) const -> std::expected<Demand, Failure> {
    const auto tried = [&](const Demand& needed) {
        const auto run = [&] {
            Schedule::Recorder recorder{*state_->machine, state_->queue, submission};
            return recorder.finish(recorder.attempt(steps)).and_then([&] { return demand(steps); });
        };
        return needed.unmeasured == 0U ? std::expected<Demand, Failure>{needed} : run();
    };
    return prepare(kernels_of(steps), data::outcomes::borrowed(submission.cancelled)).and_then([&] { return demand(steps); }).and_then(tried);
}

// --- [SUBMISSION] ----------------------------------------------------------------------

auto Queue::perform(const std::function<std::expected<void, Failure>(Schedule&)>& record, const Submission& submission) const -> std::expected<void, Failure> {
    Schedule::Recorder recorder{*state_->machine, state_->queue, submission};
    Schedule schedule{recorder};
    return recorder.finish(contain([&] { return std::invoke(record, schedule); }));
}

// --- [LENT_COMMANDS] -------------------------------------------------------------------

auto Queue::encode(std::span<const Step> steps, id<NSObject> commands, scheduling_pace pace) const -> std::expected<id<NSObject> _Nullable, Failure> {
    const auto lending = state_->lending;
    auto& pipelines = state_->machine->pipelines();
    const auto slot = [&] {
        auto taken = [&] {
            const std::unique_lock held{lending->lock};
            auto found = lending->free.empty() ? nullptr : std::move(lending->free.back());
            lending->free.resize(lending->free.size() - (found != nullptr ? 1U : 0U));
            return found;
        }();
        const auto shared = [&](std::unique_ptr<Command_slot> owned) {
            owned->constant_offset = 0U;
            owned->retain(owned->constants);
            return std::shared_ptr<Command_slot>{owned.release(), [lending](Command_slot* returned) {
                                                     returned->retire();
                                                     returned->clear();
                                                     const std::unique_lock held{lending->lock};
                                                     lending->free.emplace_back(returned);
                                                 }};
        };
        return (taken != nullptr ? std::expected<std::unique_ptr<Command_slot>, Failure>{std::move(taken)} : Command_slot::open(device())).transform(shared);
    };
    const auto latest = [&](id<MTL4CommandBuffer> buffer, id<MTL4ComputeCommandEncoder> _Nullable open) {
        return slot().and_then([&](const std::shared_ptr<Command_slot>& frame) {
            const bool whole = open == nil;
            const id<MTL4CounterHeap> heap = lending->stopwatch.heap();
            const auto span = heap != nil ? lending->stopwatch.take() : std::nullopt;
            const auto stamp = [&](NSUInteger offset) {
                std::ranges::for_each(span, [&](NSUInteger first) { [frame->encoder writeTimestampWithGranularity:MTL4TimestampGranularityPrecise intoHeap:heap atIndex:first + offset]; });
            };
            frame->commands = buffer;
            frame->encoder = whole ? [buffer computeCommandEncoder] : open;
            [frame->encoder barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageAll visibilityOptions:every_write];
            [frame->encoder barrierAfterEncoderStages:MTLStageAll beforeEncoderStages:MTLStageAll visibilityOptions:every_write];
            stamp(0U);
            const auto recorded = data::outcomes::each(std::views::enumerate(steps), [&](const auto& entry) {
                const auto& [index, step] = entry;
                return record(*frame, pipelines, state_->machine->transfer_cost_, whole, static_cast<std::size_t>(index) + 1U, step);
            });
            [frame->encoder barrierAfterEncoderStages:MTLStageAll beforeEncoderStages:MTLStageAll visibilityOptions:every_write];
            stamp(1U);
            [frame->encoder barrierAfterStages:MTLStageAll beforeQueueStages:MTLStageAll visibilityOptions:every_write];
            const id<MTL4ComputeCommandEncoder> closing = whole ? frame->encoder : nil;
            [closing endEncoding];
            frame->encoder = nil;
            [frame->resident commit];
            [buffer useResidencySet:frame->resident];
            const auto kept = std::shared_ptr<const void>{nullptr, [lending, frame, span](const void*) {
                                                              std::ranges::for_each(span, [&](NSUInteger first) {
                                                                  const auto elapsed = lending->stopwatch.elapsed([lending->stopwatch.heap() resolveCounterRange:NSMakeRange(first, 2U)]);
                                                                  std::ranges::for_each(elapsed, [&](double seconds) { frame->workloads.learn(seconds); });
                                                                  lending->stopwatch.give(first);
                                                              });
                                                          }};
            return recorded.transform([&]->id<NSObject> _Nullable {
                return static_cast<id<NSObject>>([^{
                    static_cast<void>(kept);
                } copy]);
            });
        });
    };
    const auto earlier = [&](id<MTLCommandBuffer> buffer) {
        const auto lent = std::make_shared<Lent_buffer>();
        lent->span = lending->stopwatch.samples() != nil ? lending->stopwatch.take() : std::nullopt;
        const auto runs = steps
                          | std::views::chunk_by([](const Step& left, const Step& right) static { return kind_of(left) == kind_of(right) && kind_of(left) != Kind::drawing; })
                          | std::views::transform([](auto run) static { return std::span{run}; })
                          | std::ranges::to<std::vector>();
        const auto fenced = [&](auto encoder, auto operation) {
            return with_encoder(encoder, "the command buffer opened no encoder", [&](auto open) {
                const auto fence = filled(lending->fence);
                std::ranges::for_each(fence, [&](id<MTLFence> held) { [open waitForFence:held]; });
                return std::invoke(operation, open).transform([&] { std::ranges::for_each(fence, [&](id<MTLFence> held) { [open updateFence:held]; }); });
            });
        };
        const auto written = [&](std::span<const Step> run, std::optional<NSUInteger> start, std::optional<NSUInteger> end) {
            const auto transfers = [&] {
                MTLBlitPassDescriptor* const descriptor = [MTLBlitPassDescriptor blitPassDescriptor];
                sampled(descriptor.sampleBufferAttachments[0], lending->stopwatch, start, end);
                return fenced([buffer blitCommandEncoderWithDescriptor:descriptor], [&](id<MTLBlitCommandEncoder> encoder) { return moved(run, encoder, lent->resources); });
            };
            const auto dispatches = [&] {
                MTLComputePassDescriptor* const descriptor = [MTLComputePassDescriptor computePassDescriptor];
                descriptor.dispatchType = MTLDispatchTypeConcurrent;
                sampled(descriptor.sampleBufferAttachments[0], lending->stopwatch, start, end);
                return fenced([buffer computeCommandEncoderWithDescriptor:descriptor], [&](id<MTLComputeCommandEncoder> encoder) {
                    return scheduling::record(pipelines, passes_of(run), encoder, lent->resources).transform([&](const Workloads& added) { lent->workloads.append(added); });
                });
            };
            const auto draws = [&](const Drawing& drawing) {
                MTLRenderPassDescriptor* const descriptor = render_pass(drawing);
                MTLRenderPassSampleBufferAttachmentDescriptor* const samples = descriptor.sampleBufferAttachments[0];
                samples.sampleBuffer = start || end ? lending->stopwatch.samples() : nil;
                samples.startOfVertexSampleIndex = start.value_or(MTLCounterDontSample);
                samples.endOfVertexSampleIndex = MTLCounterDontSample;
                samples.startOfFragmentSampleIndex = MTLCounterDontSample;
                samples.endOfFragmentSampleIndex = end.value_or(MTLCounterDontSample);
                return with_encoder([buffer renderCommandEncoderWithDescriptor:descriptor], "the command buffer opened no encoder", [&](id<MTLRenderCommandEncoder> encoder) {
                    return scheduling::record(pipelines, drawing, encoder, lending->fence, lent->resources).transform([&](std::vector<Pipeline> used) {
                        lent->drawn.append_range(std::move(used));
                        lent->workloads.add(timing_of(pipelines, drawing), work_of(drawing, extent_of(drawing)));
                    });
                });
            };
            const auto drawing = drawing_of(run.front());
            return drawing ? draws(*drawing) : kind_of(run.front()) == Kind::transfer ? transfers() : dispatches();
        };
        const auto recorded = data::outcomes::each(std::views::enumerate(runs), [&](const auto& entry) {
            const auto& [index, run] = entry;
            const bool last = static_cast<std::size_t>(index) + 1U == runs.size();
            return written(run, index == 0 ? lent->span : std::nullopt, last ? lent->span.transform([](NSUInteger first) static { return first + 1U; }) : std::nullopt);
        });
        [buffer addCompletedHandler:^(id<MTLCommandBuffer> done) {
            std::ranges::for_each(lent->span, [&](NSUInteger first) {
                const auto elapsed = lending->stopwatch.elapsed([lending->stopwatch.samples() resolveCounterRange:NSMakeRange(first, 2U)]).and_then([&](double seconds) {
                    return done.status == MTLCommandBufferStatusCompleted ? std::optional{seconds} : std::nullopt;
                });
                std::ranges::for_each(elapsed, [&](double seconds) { lent->workloads.learn(seconds); });
                lending->stopwatch.give(first);
            });
        }];
        return recorded.transform([]->id<NSObject> _Nullable { return nil; });
    };
    const auto within = [&](id<MTL4ComputeCommandEncoder> open) {
        const id<MTL4CommandBuffer> buffer = open.commandBuffer;
        return latest(buffer, open);
    };
    const auto encoder = [&](id<MTLComputeCommandEncoder> open) {
        NSMutableSet<id<MTLAllocation>>* const retained = [NSMutableSet new];
        return scheduling::record(pipelines, passes_of(steps), open, retained).transform([&](const Workloads&)->id<NSObject> _Nullable { return retained; });
    };
    const auto recorded = [&]->std::expected<id<NSObject> _Nullable, Failure> {
        const auto conforms = [&](Protocol* protocol) -> bool { return [commands conformsToProtocol:protocol]; };
        const auto refused = [](std::string message) { return failure(Cause::unsupported, std::move(message)); };
        const bool passes = std::ranges::all_of(steps, [](const Step& step) static { return kind_of(step) == Kind::pass; });
        const bool recordable = std::ranges::none_of(steps, [](const Step& step) static { return kind_of(step) == Kind::lent; });
        return conforms(@protocol(MTL4CommandBuffer))           ? latest(static_cast<id<MTL4CommandBuffer>>(commands), nil)
               : conforms(@protocol(MTL4ComputeCommandEncoder)) ? within(static_cast<id<MTL4ComputeCommandEncoder>>(commands))
               : conforms(@protocol(MTLCommandBuffer)) ? (recordable ? earlier(static_cast<id<MTLCommandBuffer>>(commands)) : refused("a Metal 3 command buffer takes passes, draws, fills and copies"))
               : conforms(@protocol(MTLComputeCommandEncoder)) ? (passes ? encoder(static_cast<id<MTLComputeCommandEncoder>>(commands)) : refused("a Metal 3 compute encoder takes passes alone"))
                                                               : failure(Cause::invalid, "commands are a command buffer or a compute encoder");
    };
    return contain([&] {
        return demand(steps).and_then([&](const Demand& needed) {
            const auto refused = [&] {
                return needed.unmeasured > 0U
                           ? std::format("{} passes have no time on this device yet. Prepare them before recording", needed.unmeasured)
                           : std::format("the work is predicted to take {:.1f} ms, longer than one command of {:.1f} ms", needed.seconds * 1.0e3, scheduling_pace_resolve(pace).command * 1.0e3F);
            };
            return (needed.fits(pace) ? pipelines.ready(kernels_of(steps)) : failure(Cause::unsupported, refused())).and_then(recorded);
        });
    });
}

}

#pragma clang assume_nonnull end
