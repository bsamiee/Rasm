#include "queue.hxx"

#include <dispatch/dispatch.h>
#import <objc/runtime.h>
#include <time.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <deque>
#include <format>
#include <functional>
#include <mutex>
#include <ranges>
#include <utility>
#include <variant>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/overloaded.hxx"
#include "data/outcomes/requirements.hxx"
#include "data/outcomes/traversal.hxx"
#include "encoding.hxx"
#include "pace.hxx"
#include "queue.h"

#pragma clang assume_nonnull begin

namespace graphics::scheduling {

using data::outcomes::borrowed;
using data::outcomes::each;
using data::outcomes::require;

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto timed_spans = 64UZ;
constexpr auto most_waiting = 1UZ;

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

    auto elapsed(NSUInteger first, const Commands& timed) const -> std::optional<double> {
        const auto range = NSMakeRange(first, 2U);
        NSData* const resolved = timed.visit<NSData* _Nullable>(
            data::outcomes::Overloaded{[&](const Latest&) { return [heap_ resolveCounterRange:range]; }, [&](const Earlier&) { return [samples_ resolveCounterRange:range]; }});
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

struct Frame {
    std::shared_ptr<Command_slot> slot;
    std::unique_ptr<Turn> turn;
    id<NSObject> _Nullable backing{};
    dispatch_group_t returned{dispatch_group_create()};
    dispatch_semaphore_t ended{dispatch_semaphore_create(0)};
    NSError* _Nullable error{};
    double completes{};
    Taken taken{};
    std::expected<void, Failure> commit{};
    bool trial{};
};

struct Piece {
    std::size_t index;
    simd_ulong3 first;
    simd_ulong3 part;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto caches_of(id<MTL4CommandQueue> queue) -> NSMutableArray<NSMutableData*>* {
    const SEL key = sel_registerName("schedulingCachesV3");
    @synchronized(queue) {
        NSMutableArray<NSMutableData*>* const found = objc_getAssociatedObject(queue, key);
        NSMutableArray<NSMutableData*>* const caches = found != nil ? found : [NSMutableArray new];
        objc_setAssociatedObject(queue, key, caches, OBJC_ASSOCIATION_RETAIN);
        return caches;
    }
}

}

struct Queue::State {
    id<MTL4CommandQueue> queue;
    id<MTLFence> _Nullable fence;
    std::unique_ptr<Pipelines> pipelines;
    std::shared_ptr<scheduling_clock> clock;
    Memory memory;
    Stopwatch stopwatch;
    std::shared_ptr<Timing> transfers{std::make_shared<Timing>()};
    dispatch_queue_t submissions{dispatch_queue_create(nullptr, DISPATCH_QUEUE_SERIAL)};
    std::vector<std::unique_ptr<Command_slot>> slots{};
    scheduling_usage usage{};
    std::atomic<bool> revoked{};
    mutable std::mutex lock{};
    Memory::Registration registration{memory, {.context = this, .release = [](void* context) static noexcept {
                                                   auto& state = *static_cast<State*>(context);
                                                   std::vector<std::unique_ptr<Command_slot>> idle{};
                                                   const std::unique_lock held{state.lock};
                                                   idle.swap(state.slots);
                                               }}};

    State(id<MTL4CommandQueue> owner, std::unique_ptr<Pipelines> available, scheduling_memory host)
        : queue{owner},
          fence{[owner.device newFence]},
          pipelines{std::move(available)},
          clock{scheduling_clock_of(owner), [owner](scheduling_clock*) { static_cast<void>(owner); }},
          memory{.device = owner.device, .host = host, .caches = caches_of(owner)},
          stopwatch{owner.device} {}

    auto works(const auto& steps, double timeout = 0.0, bool recording = false) const -> std::expected<std::vector<Work>, Failure> {
        return data::outcomes::traverse(steps,
            [&](const auto& step) { return work_of(*pipelines, transfers, step).and_then([&](Work work) { return work.admitted(timeout, recording).transform([&] { return std::move(work); }); }); });
    }
};

namespace {

auto uptime() noexcept -> std::chrono::steady_clock::time_point { return std::chrono::steady_clock::time_point{std::chrono::nanoseconds{clock_gettime_nsec_np(CLOCK_UPTIME_RAW)}}; }

auto deadline_after(double seconds) -> dispatch_time_t { return dispatch_time(DISPATCH_TIME_NOW, static_cast<std::int64_t>(seconds * static_cast<double>(NSEC_PER_SEC))); }

auto slot_of(const std::shared_ptr<Queue::State>& state) -> std::expected<std::shared_ptr<Command_slot>, Failure> {
    auto taken = [&] {
        const std::unique_lock held{state->lock};
        auto found = state->slots.empty() ? nullptr : std::move(state->slots.back());
        state->slots.resize(state->slots.size() - (found != nullptr ? 1U : 0U));
        return found;
    }();
    const auto returned = [state](Command_slot* slot) {
        slot->retire();
        slot->clear();
        const std::unique_lock held{state->lock};
        state->slots.emplace_back(slot);
    };
    return (taken != nullptr ? std::expected<std::unique_ptr<Command_slot>, Failure>{std::move(taken)} : Command_slot::open(state->memory)).transform([&](std::unique_ptr<Command_slot> owned) {
        return std::shared_ptr<Command_slot>{owned.release(), returned};
    });
}

// --- [PIECES]

auto pieces_of(const Work& work, const Piece& whole, double limit) -> std::vector<Piece> {
    const auto halves = work.halves(whole.part, limit);
    const auto both = [&](const Halves& cut) {
        auto pieces = pieces_of(work, {.index = whole.index, .first = whole.first, .part = cut.near}, limit);
        pieces.append_range(pieces_of(work, {.index = whole.index, .first = whole.first + cut.step, .part = cut.far}, limit));
        return pieces;
    };
    return halves ? both(*halves) : std::vector{whole};
}

// --- [RECORDING]

class Recorder final : public Schedule {
public:
    Recorder(std::shared_ptr<Queue::State> state, const Submission& submission)
        : state_{std::move(state)},
          submission_{submission},
          memory_{submission.memory > 0U ? submission.memory : state_->queue.device.recommendedMaxWorkingSetSize},
          pace_{scheduling_pace_resolve(submission.pace)} {}

    ~Recorder() override { abandon(); }

    auto wait() -> std::expected<void, Failure> override {
        return record([&] { return submit(true); });
    }

    auto attempt(std::span<const Step> steps) -> std::expected<void, Failure> {
        constexpr auto open = [](const Work& work) static { return work.tried && work.encode != nullptr; };
        trial_ = true;
        return record([&] {
            return state_->works(steps, double{pace_.timeout}).and_then([&](const std::vector<Work>& works) {
                return each(works | std::views::filter(open), [&](const Work& work) { return grow(work); });
            });
        });
    }

    auto finish(std::expected<void, Failure> recorded) -> std::expected<void, Failure> {
        return record([&] { return std::move(recorded); }).and_then([&] { return wait(); }).transform([&] {
            state_->pipelines->save();
            report(until_);
        });
    }

protected:
    auto perform(std::span<const Pass> passes, Portion portion) -> std::expected<void, Failure> override { return enter(passes, portion); }

    auto perform(std::span<const Step> steps, Portion portion) -> std::expected<void, Failure> override { return enter(steps, portion); }

private:
    struct Charge {
        std::reference_wrapper<const Work> work;
        std::vector<Storage> accesses;
        double portion;
    };

    // --- [STEPS]

    auto enter(const auto& steps, Portion portion) -> std::expected<void, Failure> {
        return record([&] {
            auto& pipelines = *state_->pipelines;
            const auto kernels = kernels_of(steps);
            landed_ = std::fmax(landed_, portion.first);
            until_ = portion.last;
            const bool ready = std::ranges::all_of(kernels, [&](const Kernel& kernel) { return pipelines.known(kernel).has_value(); });
            return require(ready, [&] { return submit(); })
                .and_then([&] { return pipelines.ready(kernels, borrowed(submission_.cancelled)); })
                .and_then([&] { return state_->works(steps); })
                .and_then([&](const std::vector<Work>& works) {
                    const auto prices = works | std::views::transform(&Work::priced) | std::ranges::to<std::vector>();
                    const auto whole = std::ranges::fold_left(prices, 0.0, std::plus{});
                    return each(std::views::zip(works, prices), [&](const auto& row) {
                        const auto& [work, price] = row;
                        return encode(work, whole > 0.0 ? (portion.last - portion.first) * price / whole : 0.0);
                    });
                });
        });
    }

    auto encode(const Work& work, double portion) -> std::expected<void, Failure> {
        const Charge charge{.work = std::cref(work), .accesses = storages(work.touched, ++charges_), .portion = portion};
        return work.enqueue             ? enqueue(work)
               : !work.encode           ? std::expected<void, Failure>{}
               : work.timing == nullptr ? apart(charge)
                                        : work.admitted(double{pace_.timeout}, false).and_then([&] { return within_budget(charge, {}, work.extent); });
    }

    auto grow(const Work& work) -> std::expected<void, Failure> {
        constexpr auto telling_share = 0.125;
        const Charge charge{.work = std::cref(work), .accesses = storages(work.touched, ++charges_), .portion = 0.0};
        const auto next = [&](simd_ulong3 part) {
            const simd_ulong3 first = (work.extent - part) / 2U / work.grain * work.grain;
            return within_budget(charge, first, part, true).and_then([&] { return submit(true); }).transform([&] {
                const auto trial = work.timing->tried();
                const bool tells = simd_equal(part, work.extent) || !known(trial) || trial.seconds >= telling_share * static_cast<double>(pace_.command);
                return tells ? std::nullopt : std::optional{simd_min(work.extent, part * 2U)};
            });
        };
        const auto least = simd_min(work.least, work.extent);
        const auto grown = [&] { return data::outcomes::iterate(least, next).transform([](simd_ulong3) static {}); };
        return require(!work.needs_trial(), [&] { return work.constrained ? next(least).transform([](const auto&) static {}) : grown(); });
    }

    auto enqueue(const Work& work) -> std::expected<void, Failure> {
        const auto update = [&] {
            const dispatch_group_t returned = dispatch_group_create();
            const auto outcome = std::make_shared<std::expected<void, Failure>>();
            const id<MTL4CommandQueue> queue = state_->queue;
            const auto stated = work.enqueue;
            dispatch_group_async(returned, state_->submissions, ^{
                *outcome = contain([&] -> std::expected<void, Failure> {
                    stated(queue);
                    return {};
                });
            });
            const bool answered = dispatch_group_wait(returned, deadline_after(static_cast<double>(pace_.timeout))) == 0;
            return answered ? *outcome : failure(Cause::timed_out, std::format("the queue has not taken a change of sparse tiles after {} s", pace_.timeout));
        };
        return submit(true).and_then([&] { return proceeds(); }).and_then(update);
    }

    // --- [BUDGET]

    auto crowded(const Charge& charge) const -> bool { return frame_->slot->in_flight.with(charge.accesses) > memory_; }

    auto drain() -> std::expected<void, Failure> {
        return settle(0UZ).transform([&] { frame_->slot->in_flight = frame_->slot->own; });
    }

    auto within_budget(const Charge& charge, simd_ulong3 first, simd_ulong3 part, bool whole = false) -> std::expected<void, Failure> {
        return begin().and_then([&] {
            const Work& work = charge.work;
            auto& slot = *frame_->slot;
            const auto cost = work.cost();
            const auto amount = work.amount(part);
            const auto budget = static_cast<double>(std::min(pace_.command, pace_.timeout));
            const bool probing = !known(cost) || amount > cost.proven;
            const auto seconds = scheduling_cost_estimate(cost, amount);
            const bool full = !slot.workloads.entries.empty() && (probing || crowded(charge) || slot.workloads.predicted + seconds > budget);
            const bool waiting = crowded(charge) && !sent_.empty();
            const auto halves = whole && (!known(cost) || seconds <= double{pace_.timeout}) ? std::nullopt : work.halves(part, budget, double{pace_.timeout});
            const auto split = [&](const Halves& cut) { return within_budget(charge, first, cut.near).and_then([&] { return within_budget(charge, first + cut.step, cut.far); }); };
            const auto again = [&] { return within_budget(charge, first, part, whole); };
            const auto account = [&] {
                slot.workloads.add(work.timing, amount);
                frame_->completes += charge.portion * amount / work.amount(work.extent);
                return require(!probing && seconds <= budget, [&] { return submit(true); });
            };
            return halves ? split(*halves) : full ? submit().and_then(again) : waiting ? drain().and_then(again) : work.encode(slot, charge.accesses, first, part).and_then(account);
        });
    }

    auto apart(const Charge& charge) -> std::expected<void, Failure> {
        return submit()
            .and_then([&] { return begin(); })
            .and_then([&] { return require(!crowded(charge), [&] { return drain(); }); })
            .and_then([&] { return charge.work.get().encode(*frame_->slot, charge.accesses, {}, charge.work.get().extent); })
            .and_then([&] {
                frame_->completes += charge.portion;
                return submit(true);
            });
    }

    // --- [OUTCOMES]

    auto record(std::invocable auto operation) -> std::expected<void, Failure> {
        const auto contained = [&] {
            const auto result = contain(operation);
            const auto drains = [&] {
                abandon();
                return drained(result, sent_.empty() || result.error().cause == Cause::timed_out ? std::expected<void, Failure>{} : settle(0UZ));
            };
            return result ? result : drains();
        };
        const auto entered = [&] {
            constexpr auto release = [](std::atomic_flag* flag) static { flag->clear(std::memory_order_release); };
            const std::unique_ptr<std::atomic_flag, decltype(release)> held{&recording_, release};
            return contained();
        };
        return recording_.test_and_set(std::memory_order_acquire) ? failure(Cause::invalid, "a schedule cannot be entered again while it records") : entered();
    }

    auto abandon() -> void {
        std::ranges::for_each(borrowed(frame_.get()), [](Frame& frame) static {
            frame.slot->retire();
            [frame.slot->commands endCommandBuffer];
        });
        frame_.reset();
    }

    auto report(double share) const -> void {
        std::ranges::for_each(borrowed(submission_.share), [&](double& into) { std::atomic_ref<double>{into}.store(share, std::memory_order_relaxed); });
    }

    auto proceeds() const -> std::expected<void, Failure> {
        return stopped(borrowed(submission_.cancelled)) ? failure(Cause::cancelled, "the caller stopped the work") : std::expected<void, Failure>{};
    }

    // --- [SUBMISSION]

    auto begin() -> std::expected<void, Failure> {
        const auto opened = [&] {
            auto turn = std::make_unique<Turn>(state_->clock, pace_, borrowed(submission_.cancelled), uptime);
            const auto start = [&](std::shared_ptr<Command_slot> slot) {
                std::ranges::for_each(
                    sent_, [&](const std::shared_ptr<Frame>& before) { std::ranges::for_each(before->slot->own.sizes, [&](const auto& entry) { slot->in_flight.add(entry.first, entry.second); }); });
                [slot->allocator reset];
                [slot->commands beginCommandBufferWithAllocator:slot->allocator];
                frame_ = std::make_shared<Frame>(Frame{.slot = slot, .turn = std::move(turn), .backing = submission_.retained, .trial = trial_});
                @autoreleasepool {
                    return slot->begin(Latest{.commands = slot->commands});
                }
            };
            return settle(most_waiting).and_then([&] { return turn->enter(); }).and_then([&] { return slot_of(state_); }).and_then(start);
        };
        return frame_ != nullptr ? outcome_ : opened();
    }

    auto submit(bool settled = false) -> std::expected<void, Failure> {
        const auto send = [&] {
            const auto frame = std::exchange(frame_, nullptr);
            MTL4CommitOptions* const options = [MTL4CommitOptions new];
            [options addFeedbackHandler:^(id<MTL4CommitFeedback> feedback) {
                const auto start = feedback.GPUStartTime;
                frame->taken = frame->turn->land(uptime(), start > 0.0 ? feedback.GPUEndTime - start : 0.0);
                frame->error = feedback.error;
                dispatch_group_notify(frame->returned, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                    frame->slot->retire();
                    frame->backing = nil;
                    dispatch_semaphore_signal(frame->ended);
                });
            }];
            frame->slot->end(settled);
            [frame->slot->commands endCommandBuffer];
            const id<MTL4CommandQueue> queue = state_->queue;
            dispatch_group_async(frame->returned, state_->submissions, ^{
                frame->commit = contain([&] -> std::expected<void, Failure> {
                    const id<MTL4CommandBuffer> recorded = frame->slot->commands;
                    [queue commit:&recorded count:1U options:options];
                    return {};
                }).transform_error([&](Failure cause) {
                    frame->turn->land(uptime());
                    frame->slot->retire();
                    return cause;
                });
            });
            sent_.push_back(frame);
            const bool overlaps = !settled && pace_.share >= scheduling_pace_most.share;
            const bool accepted = dispatch_group_wait(frame->returned, deadline_after(static_cast<double>(pace_.timeout))) == 0 && frame->commit;
            return settle(accepted && overlaps ? most_waiting : 0UZ);
        };
        return frame_ == nullptr ? settle(settled ? 0UZ : most_waiting) : settle(most_waiting).and_then([&] { return frame_->turn->commit(); }).and_then(send);
    }

    auto settle(std::size_t remaining) -> std::expected<void, Failure> {
        const auto land = [&](const std::shared_ptr<Frame>& ended) {
            const auto& frame = *ended;
            sent_.pop_front();
            auto& slot = *frame.slot;
            const auto [occupied, measured] = frame.taken;
            const auto outcome = frame.error != nil ? failure(frame.error, "the GPU stopped") : frame.commit;
            const auto elapsed = measured.value_or(slot.workloads.entries.size() == 1U ? occupied : 0.0);
            outcome_ = drained(
                outcome_, outcome.transform([&] { std::ranges::for_each(std::views::repeat(elapsed, elapsed > 0.0 ? 1 : 0), [&](double seconds) { slot.workloads.learn(seconds, frame.trial); }); }));
            landed_ += outcome ? frame.completes : 0.0;
            report(std::fmin(landed_, until_));
            state_->revoked.store(state_->revoked.load(std::memory_order_relaxed) || fault_of(frame.error) == Fault::submissions_refused, std::memory_order_relaxed);
            const auto took = measured.value_or(0.0);
            const std::unique_lock counting{state_->lock};
            const auto [longest, seconds, peak] = state_->usage;
            state_->usage = {.longest = std::max(longest, took), .seconds = seconds + took, .peak = std::max(peak, slot.in_flight.bytes)};
        };
        const auto landed = each(std::views::indices(sent_.size()) | std::views::reverse, [&](std::size_t behind) -> std::expected<void, Failure> {
            const auto frame = sent_.front();
            const auto left = frame->turn->left();
            const bool waits = behind >= remaining;
            const auto ready = [&](double seconds) {
                const auto until = seconds > 0.0 ? deadline_after(seconds) : DISPATCH_TIME_NOW;
                return dispatch_group_wait(frame->returned, until) == 0 && (!frame->commit || dispatch_semaphore_wait(frame->ended, until) == 0);
            };
            const bool completed = ready(waits ? left : 0.0) || (waits && ready(frame->turn->left()));
            std::ranges::for_each(std::views::repeat(frame, completed ? 1 : 0), land);
            return !completed && (waits || left <= 0.0)
                       ? failure(Cause::timed_out, std::format("the queue has not ended a command of this work after {} s, held by it or by what stands before it", pace_.timeout))
                       : std::expected<void, Failure>{};
        }).and_then([&] {
            return state_->revoked.load(std::memory_order_relaxed) ? failure(Cause::timed_out, "the system takes no more GPU work from this process after repeated faults")
                                                                   : std::expected<void, Failure>{};
        });
        return drained(outcome_, landed);
    }

    std::shared_ptr<Queue::State> state_;
    std::shared_ptr<Frame> frame_{};
    std::deque<std::shared_ptr<Frame>> sent_{};
    std::expected<void, Failure> outcome_{};
    Submission submission_;
    std::uint64_t memory_;
    std::size_t charges_{};
    double landed_{};
    double until_{1.0};
    scheduling_pace pace_;
    std::atomic_flag recording_{};
    bool trial_{};
};

}

// --- [SCHEDULES]

Schedule::~Schedule() = default;

// --- [OPENING]

auto Queue::open(id<MTL4CommandQueue> queue, const Opening& opening) -> std::expected<std::shared_ptr<Queue>, Failure> {
    const id<MTLDevice> device = queue.device;
    return Pipelines::open(device, opening).and_then([&](std::unique_ptr<Pipelines> pipelines) {
        const auto add = [&](id<MTLLibrary> library) { return pipelines->add(library); };
        return each(opening.shaders, [&](const scheduling_shaders& shaders) {
            return library_of(device, shaders).and_then(add);
        }).and_then([&] {
              return each(opening.libraries, add);
          }).transform([&] { return std::make_shared<Queue>(std::make_shared<State>(queue, std::move(pipelines), opening.memory), opening.limit(device)); });
    });
}

auto Queue::device() const -> id<MTLDevice> { return state_->queue.device; }

auto Queue::memory() const -> Memory { return state_->memory; }

auto Queue::usage() const -> scheduling_usage {
    const std::unique_lock held{state_->lock};
    return state_->usage;
}

auto Queue::library(const std::string& function) const -> id<MTLLibrary> _Nullable { return state_->pipelines->library(function); }

// --- [PIPELINES]

auto Queue::begin(std::span<const Kernel> kernels) const -> void { state_->pipelines->begin(kernels); }

auto Queue::built(const Kernel& kernel) const -> std::optional<Built> {
    auto exact = kernel;
    exact.omitted.reset();
    return state_->pipelines->known(exact).transform([](const Pipeline& found) static {
        const auto dispatched = found.dispatched();
        return Built{
            .took = found.built(),
            .group_threads = dispatched.maxTotalThreadsPerThreadgroup,
            .group_bytes = dispatched.staticThreadgroupMemoryLength,
            .sample_bytes = found.raster().transform([](const Raster_state& drawn) static { return drawn.pipeline.imageblockSampleLength; }).value_or(0UZ)
        };
    });
}

auto Queue::prepare(std::span<const Kernel> kernels, std::optional<const std::uint32_t&> cancelled) const -> std::expected<void, Failure> { return state_->pipelines->prepare(kernels, cancelled); }

auto Queue::pipeline(const Kernel& kernel) const -> std::expected<id<MTLComputePipelineState>, Failure> {
    return state_->pipelines->find(kernel).and_then(
        [](const Pipeline& found) static { return required<id<MTLComputePipelineState>>(found.dispatched(), "a draw has no compute pipeline", Cause::invalid); });
}

auto Queue::demand(std::span<const Step> steps) const -> std::expected<Demand, Failure> {
    return state_->works(steps).transform([](const std::vector<Work>& works) static { return scheduling::demand(works); });
}

auto Queue::prepare(std::span<const Step> steps, const Submission& submission) const -> std::expected<Demand, Failure> {
    const auto estimate = [&] {
        return state_->works(steps, double{scheduling_pace_resolve(submission.pace).timeout}).transform([](const std::vector<Work>& works) static { return scheduling::demand(works); });
    };
    const auto tried = [&](const Demand& needed) {
        const auto run = [&] {
            Recorder recorder{state_, submission};
            return recorder.finish(recorder.attempt(steps)).and_then(estimate);
        };
        return needed.unmeasured == 0U ? std::expected<Demand, Failure>{needed} : run();
    };
    return prepare(kernels_of(steps), borrowed(submission.cancelled)).and_then(estimate).and_then(tried);
}

// --- [SUBMISSION]

auto Queue::perform(const std::function<std::expected<void, Failure>(Schedule&)>& record, const Submission& submission) const -> std::expected<void, Failure> {
    Recorder recorder{state_, submission};
    return recorder.finish(contain([&] { return std::invoke(record, recorder); }));
}

// --- [LENT_COMMANDS]

auto Queue::encode(std::span<const Step> steps, scheduling_commands& commands, std::shared_ptr<const void> backing) const -> Lent {
    const auto most = static_cast<double>(scheduling_pace_most.command);
    const auto limit = commands.longest > 0.0 ? std::fmin(commands.longest, most) : most;
    const auto conforms = [&](Protocol* protocol) -> bool { return [commands.current conformsToProtocol:protocol]; };
    const bool buffered = conforms(@protocol(MTLCommandBuffer));
    const bool earlier_pass = conforms(@protocol(MTLRenderCommandEncoder));
    const bool drawn_into = earlier_pass || conforms(@protocol(MTL4RenderCommandEncoder));
    NSMutableArray<id<NSObject>>* const objects = [NSMutableArray new];
    const auto write = [&](std::span<const Step> stated, std::span<const Work> works, std::span<const Piece> pieces) {
        const auto remaining = pieces.empty() ? std::span<const Step>{} : stated.subspan(pieces.front().index);
        const auto recorded = [&](Commands into, const std::shared_ptr<Command_slot>& slot) {
            const bool clocked = into.visit<bool>(data::outcomes::Overloaded{
                [&](Latest& model) {
                    model.heap = state_->stopwatch.heap();
                    return model.heap != nil && model.pass == nil;
                },
                [&](Earlier& model) {
                    model.samples = state_->stopwatch.samples();
                    return model.samples != nil && model.commands != nil;
                }
            });
            slot->fence = state_->fence;
            slot->span = clocked ? state_->stopwatch.take() : std::nullopt;
            const auto landed = [state = state_, slot, backing](const bool* ended) {
                const std::unique_ptr<const bool> held{ended};
                std::ranges::for_each(slot->span, [&](NSUInteger first) {
                    const auto elapsed = *held ? state->stopwatch.elapsed(first, slot->into) : std::nullopt;
                    std::ranges::for_each(elapsed, [&](double seconds) { slot->workloads.learn(seconds); });
                    state->stopwatch.give(first);
                });
            };
            const std::shared_ptr<bool> ended{std::make_unique<bool>(!buffered).release(), landed};
            const auto handled = [&] {
                [static_cast<id<MTLCommandBuffer>>(commands.current) addCompletedHandler:^(id<MTLCommandBuffer> done) {
                    *ended = done.status == MTLCommandBufferStatusCompleted;
                }];
            };
            const auto handed = [&] {
                [objects addObject:static_cast<id<NSObject>>([^{
                    static_cast<void>(ended);
                } copy])];
            };
            buffered ? handled() : handed();
            const auto outcome = slot->begin(std::move(into)).and_then([&] {
                return each(pieces, [&](const Piece& piece) {
                    const Work& work = works[piece.index];
                    const auto encoded = [&] {
                        return work.encode(*slot, storages(work.touched, piece.index + 1U), piece.first, piece.part).transform([&] {
                            const auto priced = std::views::repeat(work.timing, work.timing != nullptr ? 1 : 0);
                            std::ranges::for_each(priced, [&](const std::shared_ptr<Timing>& timing) { slot->workloads.add(timing, work.amount(piece.part)); });
                        });
                    };
                    return work.encode ? encoded() : std::expected<void, Failure>{};
                });
            });
            slot->end(true);
            return outcome;
        };
        return lent(commands.current, remaining).and_then([&](const Commands& into) {
            return slot_of(state_).and_then([&](const std::shared_ptr<Command_slot>& slot) { return recorded(into, slot); });
        });
    };
    const auto renew = [&] -> std::expected<void, Failure> {
        constexpr auto dispatches = [](id<NSObject> _Nullable held) static {
            return [held conformsToProtocol:@protocol(MTLComputeCommandEncoder)] ? static_cast<id<MTLComputeCommandEncoder>>(held) : nil;
        };
        const auto fences = filled(state_->fence);
        std::ranges::for_each(fences, [&](id<MTLFence> fence) { [dispatches(commands.current) updateFence:fence]; });
        const id<NSObject> next = (__bridge id<NSObject>)commands.next(commands.context, std::exchange(commands.seconds, 0.0));
        std::ranges::for_each(fences, [&](id<MTLFence> fence) { [dispatches(next) waitForFence:fence]; });
        commands.current = next != nil ? next : commands.current;
        return next != nil ? std::expected<void, Failure>{} : failure(Cause::cancelled, "the caller lent no further command buffer");
    };
    const auto entered = [&](std::span<const Step> stated, std::span<const Work> works) {
        const auto needed = time_of(works);
        const auto pieces = std::views::enumerate(works)
                            | std::views::transform([&](const auto& row) {
                                  const auto& [index, work] = row;
                                  const Piece whole{.index = static_cast<std::size_t>(index), .first = {}, .part = work.extent};
                                  const bool divides = commands.next != nullptr && !drawn_into && work.timing != nullptr && known(work.cost());
                                  return divides ? pieces_of(work, whole, limit) : std::vector{whole};
                              })
                            | std::views::join
                            | std::ranges::to<std::vector>();
        std::size_t first{};
        commands.seconds = 0.0;
        const auto send = [&](std::size_t last) {
            const auto count = last - first;
            return write(stated, works, std::span{pieces}.subspan(std::exchange(first, last), count));
        };
        return valid({{.holds = drawn_into || needed.unmeasured == 0U, .cause = Cause::unsupported, .reason = "a pass has never run on this device. Prepare the work or run it once before recording"},
                         {.holds = drawn_into || commands.next != nullptr || needed.seconds <= limit,
                             .cause = Cause::unsupported,
                             .reason = "the work takes longer than one command may, and the caller lends no further buffer"}})
            .and_then([&] {
                return each(std::views::enumerate(pieces), [&](const auto& row) {
                    const auto& [at, piece] = row;
                    const auto index = static_cast<std::size_t>(at);
                    const auto seconds = works[piece.index].seconds(piece.part);
                    const bool full = commands.next != nullptr && index > first && commands.seconds + seconds > limit;
                    return (full ? send(index).and_then(renew) : std::expected<void, Failure>{}).transform([&] { commands.seconds += seconds; });
                });
            })
            .and_then([&] { return send(pieces.size()); });
    };
    const auto compiled = [&](const std::vector<Kernel>& kernels) {
        const auto begin = [&] {
            state_->pipelines->begin(kernels);
            return std::expected<void, Failure>{};
        };
        return drawn_into ? state_->pipelines->ready(kernels) : begin();
    };
    const auto open = [&]() -> bool {
        const auto buffer = static_cast<id<MTLCommandBuffer>>(commands.current);
        return buffer.device == state_->queue.device && buffer.status <= MTLCommandBufferStatusEnqueued;
    };
    const auto outcome = contain([&] {
        const auto refit = commands.attachments != nullptr ? fitted(steps, *commands.attachments, earlier_pass) : std::vector<Step>{};
        const std::span<const Step> stated = commands.attachments != nullptr ? std::span<const Step>{refit} : steps;
        return valid({{.holds = !buffered || open(), .reason = "a lent command buffer is still open for encoding, on the device of the queue"},
                         {.holds = drawn_into == (commands.attachments != nullptr), .reason = "a render encoder, and it alone, comes with the formats of its pass"},
                         {.holds = commands.attachments == nullptr || commands.attachments->color_formats[0] != 0U, .reason = "draws go into the first color attachment, which has no format"}})
            .and_then([&] { return compiled(kernels_of(stated)); })
            .and_then([&] { return state_->works(stated, 0.0, true); })
            .and_then([&](const std::vector<Work>& works) { return entered(stated, works); });
    });
    return {.outcome = outcome, .retained = buffered ? nil : objects};
}

auto Queue::encode(std::span<const Operation> operations, scheduling_commands& commands) const -> Lent {
    const bool passing = commands.attachments != nullptr;
    const bool marked = !passing && ![commands.current conformsToProtocol:@protocol(MTLComputeCommandEncoder)];
    auto written =
        recorded(operations, marked, passing).transform([&](const Recording& recording) { return encode(recording.steps, commands, recording.retained); }).transform_error([](Failure failure) static {
            return Lent{.outcome = std::unexpected{std::move(failure)}};
        });
    auto made = written ? *std::move(written) : std::move(written).error();
    made.outcome = followed(operations, std::move(made.outcome));
    return made;
}

}

#pragma clang assume_nonnull end
