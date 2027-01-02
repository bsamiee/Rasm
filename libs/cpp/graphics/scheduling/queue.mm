#include "queue.hxx"

#include <algorithm>
#include <array>
#include <atomic>
#include <bit>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <ctime>
#include <deque>
#include <format>
#include <functional>
#include <limits>
#include <mutex>
#include <ranges>
#include <utility>
#include <vector>

#include <dispatch/dispatch.h>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/overloaded.hxx"
#include "data/outcomes/requirements.hxx"
#include "data/outcomes/traversal.hxx"

#include "associations.hxx"
#include "encoding.hxx"
#include "pace.h"
#include "pace.hxx"
#include "queue.h"

#pragma clang assume_nonnull begin

namespace graphics::scheduling {

using data::outcomes::borrowed;
using data::outcomes::each;
using data::outcomes::require;

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto most_waiting = 1UZ;

// --- [TYPES] ---------------------------------------------------------------------------

class Stopwatch {
public:
    explicit Stopwatch(id<MTLDevice> device)
        : period_{1.0 / static_cast<double>([device queryTimestampFrequency])} {
        MTL4CounterHeapDescriptor* const entries = [MTL4CounterHeapDescriptor new];
        entries.type = MTL4CounterHeapTypeTimestamp;
        entries.count = ended_.size() * 2U;
        heap_ = [device newCounterHeapWithDescriptor:entries error:nil];
        [heap_ invalidateCounterRange:NSMakeRange(0U, entries.count)];
        const auto held = [](id<MTLCounterSet> set, NSUInteger, BOOL*) -> BOOL { return [set.name isEqualToString:MTLCommonCounterSetTimestamp]; };
        const auto found = [device.counterSets indexOfObjectPassingTest:held];
        MTLCounterSampleBufferDescriptor* const samples = [MTLCounterSampleBufferDescriptor new];
        samples.counterSet = found != NSNotFound ? device.counterSets[found] : nil;
        samples.storageMode = MTLStorageModeShared;
        samples.sampleCount = entries.count;
        samples_ = found != NSNotFound && [device supportsCounterSampling:MTLCounterSamplingPointAtStageBoundary] ? [device newCounterSampleBufferWithDescriptor:samples error:nil] : nil;
    }

    auto take(Commands& into) -> std::optional<NSUInteger> {
        const bool timed = into.visit<bool>(data::outcomes::Overloaded{
            [&](Latest& model) {
                model.heap = model.pass == nil ? heap_ : nil;
                return model.heap != nil;
            },
            [&](Earlier& model) {
                model.samples = model.commands != nil ? samples_ : nil;
                return model.samples != nil;
            }
        });
        constexpr auto full = std::numeric_limits<decltype(taken_)::value_type>::max();
        const auto prior = data::outcomes::iterate(timed ? taken_.load(std::memory_order_relaxed) : full, [&](std::uint64_t held) {
            auto seen = held;
            return held == full || taken_.compare_exchange_weak(seen, held | (held + 1U), std::memory_order_acquire) ? std::nullopt : std::optional{seen};
        });
        return prior == full ? std::nullopt : std::optional{static_cast<NSUInteger>(std::countr_one(prior)) * 2U};
    }

    auto give(NSUInteger first) -> void { taken_.fetch_and(~(1ULL << (first / 2U)), std::memory_order_release); }

    auto elapsed(NSUInteger first, const Commands& timed) -> std::optional<double> {
        const auto range = NSMakeRange(first, 2U);
        const auto earlier = data::outcomes::alternative<Earlier>(timed);
        NSData* const resolved = earlier ? [samples_ resolveCounterRange:range] : [heap_ resolveCounterRange:range];
        std::array<std::uint64_t, 2> stamps{};
        [resolved getBytes:&stamps length:sizeof stamps];
        const auto [start, end] = stamps;
        const bool fresh = earlier || (resolved != nil && std::exchange(ended_[first / 2U], end) != end);
        return fresh && start != 0U && start != MTLCounterErrorValue && end != MTLCounterErrorValue && end > start ? std::optional{static_cast<double>(end - start) * period_} : std::nullopt;
    }

private:
    double period_;
    id<MTL4CounterHeap> _Nullable heap_{};
    id<MTLCounterSampleBuffer> _Nullable samples_{};
    std::atomic<std::uint64_t> taken_{};
    std::array<std::uint64_t, std::numeric_limits<decltype(taken_)::value_type>::digits> ended_{};
};

static_assert(sizeof(MTL4TimestampHeapEntry) == sizeof(std::uint64_t) && sizeof(MTLCounterResultTimestamp) == sizeof(std::uint64_t));

struct Frame {
    std::shared_ptr<Command_slot> slot;
    std::unique_ptr<Turn> turn;
    dispatch_group_t returned{dispatch_group_create()};
    dispatch_semaphore_t ended{dispatch_semaphore_create(0)};
    NSError* _Nullable error{};
    double completes{};
    Taken taken{};
    std::expected<void, Failure> commit{};
    bool trial{};
};

struct Piece {
    std::reference_wrapper<const Work> work;
    double amount;
    std::optional<double> seconds;
    simd_ulong3 first;
    simd_ulong3 part;
};

}

struct Queue::State {
    id<MTL4CommandQueue> queue;
    std::unique_ptr<Pipelines> pipelines;
    std::shared_ptr<scheduling_clock> clock;
    Memory memory;
    std::optional<Stopwatch> stopwatch{};
    std::once_flag counters{};
    std::shared_ptr<Timing> transfers{std::make_shared<Timing>()};
    dispatch_queue_t submissions{dispatch_queue_create(nullptr, DISPATCH_QUEUE_SERIAL)};
    std::unique_ptr<Command_slot> slots{};
    scheduling_usage usage{};
    std::atomic<bool> revoked{};
    mutable std::mutex lock{};
    Memory::Registration registration{memory, {.context = this, .release = [](void* context) static noexcept {
                                                   auto& state = *static_cast<State*>(context);
                                                   std::unique_ptr<Command_slot> idle{};
                                                   const std::unique_lock held{state.lock};
                                                   idle.swap(state.slots);
                                               }}};

    State(id<MTL4CommandQueue> owner, std::unique_ptr<Pipelines> available, scheduling_memory host)
        : queue{owner}, pipelines{std::move(available)}, clock{scheduling_clock_of(owner), [owner](scheduling_clock*) { static_cast<void>(owner); }}, memory {
        .device = owner.device, .host = host, .caches = scheduling_associated(owner, @selector(schedulingCachesV3), ^{
            return [NSMutableArray new];
        })
    }

    {
    }

    auto works(const auto& steps, double timeout = 0.0, std::size_t first = 0U) const -> std::expected<std::vector<Work>, Failure> {
        const auto admit = [&](Work work) {
            std::ranges::fill(work.accesses | std::views::transform(&Storage::step), ++first);
            return work.admitted(timeout).transform([&] { return std::move(work); });
        };
        return data::outcomes::traverse(steps, [&](const auto& step) { return work_of(*pipelines, transfers, step).and_then(admit); });
    }
};

namespace {

class Recorder final : public Schedule {
public:
    Recorder(std::shared_ptr<Queue::State> state, const Submission& submission)
        : state_{std::move(state)},
          submission_{submission},
          memory_{submission.memory > 0U ? submission.memory : state_->queue.device.recommendedMaxWorkingSetSize},
          pace_{scheduling_pace_resolve(submission.pace)} {}

    auto wait() -> std::expected<void, Failure> override;
    auto attempt(std::span<const Work> works) -> std::expected<void, Failure>;
    auto finish(std::expected<void, Failure> recorded) -> std::expected<void, Failure>;
    auto run(std::span<const Pass> passes, Portion portion) -> std::expected<void, Failure> override;
    auto run(std::span<const Step> steps, Portion portion) -> std::expected<void, Failure> override;

private:
    auto enter(const auto& steps, Portion portion) -> std::expected<void, Failure>;
    auto encode(const Work& work, double portion) -> std::expected<void, Failure>;
    auto grow(const Work& work) -> std::expected<void, Failure>;
    auto enqueue(const Work& work) -> std::expected<void, Failure>;

    auto crowded(const Work& work) const -> bool;
    auto drain() -> std::expected<void, Failure>;
    auto within_budget(const Work& work, simd_ulong3 first, simd_ulong3 part, double portion, bool whole = false) -> std::expected<void, Failure>;
    auto apart(const Work& work, double portion) -> std::expected<void, Failure>;

    auto record(std::invocable auto operation) -> std::expected<void, Failure>;
    auto report(double share) const -> void;
    auto proceeds() const -> std::expected<void, Failure>;

    auto begin() -> std::expected<void, Failure>;
    auto submit(bool settled = false) -> std::expected<void, Failure>;
    auto settle(std::size_t remaining) -> std::expected<void, Failure>;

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

// --- [OPERATIONS] ----------------------------------------------------------------------

auto deadline_after(double seconds) -> dispatch_time_t { return dispatch_time(DISPATCH_TIME_NOW, static_cast<std::int64_t>(seconds * static_cast<double>(NSEC_PER_SEC))); }

auto slot_of(const std::shared_ptr<Queue::State>& state) -> std::expected<std::shared_ptr<Command_slot>, Failure> {
    auto taken = [&] {
        const std::unique_lock held{state->lock};
        auto found = std::move(state->slots);
        state->slots = found != nullptr ? std::move(found->next) : nullptr;
        return found;
    }();
    const auto returned = [state](Command_slot* slot) {
        std::ranges::for_each(slot->span, [&](NSUInteger first) {
            const auto elapsed = slot->completed ? state->stopwatch->elapsed(first, slot->into) : std::nullopt;
            std::ranges::for_each(elapsed, [&](double seconds) { slot->workloads.learn(seconds); });
            state->stopwatch->give(first);
        });
        slot->retire();
        slot->clear();
        const std::unique_lock held{state->lock};
        slot->next = std::move(state->slots);
        state->slots.reset(slot);
    };
    return (taken != nullptr ? std::expected<std::unique_ptr<Command_slot>, Failure>{std::move(taken)} : Command_slot::open(state->memory)).transform([&](std::unique_ptr<Command_slot> owned) {
        return std::shared_ptr<Command_slot>{owned.release(), returned};
    });
}

auto pieces_of(std::span<const Work> works, double limit, const scheduling_commands& commands) -> std::expected<std::vector<Piece>, Failure> {
    const bool drawing = commands.attachments != nullptr;
    const bool divisible = !drawing && commands.next != nullptr;
    std::vector<Piece> pieces{};
    pieces.reserve(works.size());
    const auto append = [&](const Work& work) {
        const auto cost = work.cost();
        const auto unmeasured = [&] {
            return failure(Cause::unsupported,
                work.kernel.empty() ? "a pass has never run on this device. Prepare the work or run it once before recording"
                                    : std::format("'{}' has no measurement on this device. Prepare or run the operation first", work.kernel));
        };
        const auto divide = [&](this const auto& self, simd_ulong3 first, simd_ulong3 part) -> void {
            const auto amount = work.amount(part);
            const auto halves = divisible && known(cost) && scheduling_cost_permits(cost, amount, limit) == 0U ? work.halves(part, true) : std::nullopt;
            const auto split = [&](const Halves& cut) {
                self(first, cut.near);
                self(first + cut.step, cut.far);
            };
            halves ? split(*halves)
                   : pieces.push_back({.work = work, .amount = amount, .seconds = known(cost) ? std::optional{scheduling_cost_estimate(cost, amount)} : std::nullopt, .first = first, .part = part});
        };
        return require(drawing || !work.tried || known(cost), unmeasured).transform([&] { divide({}, work.extent); });
    };
    auto encoded = works | std::views::filter([drawing](const Work& work) { return work.encode != nullptr || (!drawing && work.tried); });
    return each(encoded, append).transform([&] { return std::move(pieces); });
}

// --- [RECORDING]

auto Recorder::wait() -> std::expected<void, Failure> {
    return record([&] { return submit(true); });
}

auto Recorder::attempt(std::span<const Work> works) -> std::expected<void, Failure> {
    constexpr auto open = [](const Work& work) static { return work.tried && work.encode != nullptr; };
    trial_ = true;
    return record([&] { return each(works | std::views::filter(open), [&](const Work& work) { return grow(work); }); });
}

auto Recorder::finish(std::expected<void, Failure> recorded) -> std::expected<void, Failure> {
    return record([&] { return std::move(recorded); }).and_then([&] { return wait(); }).transform([&] {
        state_->pipelines->save();
        report(until_);
    });
}

auto Recorder::run(std::span<const Pass> passes, Portion portion) -> std::expected<void, Failure> { return enter(passes, portion); }

auto Recorder::run(std::span<const Step> steps, Portion portion) -> std::expected<void, Failure> { return enter(steps, portion); }

auto Recorder::enter(const auto& steps, Portion portion) -> std::expected<void, Failure> {
    return record([&] {
        auto& pipelines = *state_->pipelines;
        const auto kernels = kernels_of(steps);
        landed_ = std::fmax(landed_, portion.first);
        until_ = portion.last;
        const bool ready = std::ranges::all_of(kernels, [&](const Kernel& kernel) { return pipelines.known(kernel).has_value(); });
        return require(ready, [&] { return submit(); })
            .and_then([&] { return pipelines.ready(kernels, borrowed(submission_.cancelled)); })
            .and_then([&] { return state_->works(steps, 0.0, std::exchange(charges_, charges_ + steps.size())); })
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

auto Recorder::encode(const Work& work, double portion) -> std::expected<void, Failure> {
    return work.enqueue             ? enqueue(work)
           : !work.encode           ? std::expected<void, Failure>{}
           : work.timing == nullptr ? apart(work, portion)
                                    : work.admitted(double{pace_.timeout}).and_then([&] { return within_budget(work, {}, work.extent, portion); });
}

auto Recorder::grow(const Work& work) -> std::expected<void, Failure> {
    constexpr auto telling_share = 0.125;
    const auto next = [&](simd_ulong3 part) {
        const simd_ulong3 first = (work.extent - part) / 2U / work.grain * work.grain;
        return within_budget(work, first, part, 0.0, true).and_then([&] { return submit(true); }).transform([&] {
            const auto trial = work.timing->tried();
            const bool tells = simd_equal(part, work.extent) || !known(trial) || trial.seconds >= telling_share * static_cast<double>(pace_.command);
            return tells ? std::nullopt : std::optional{simd_min(work.extent, part * 2U)};
        });
    };
    const auto least = simd_min(work.least, work.extent);
    const auto grown = [&] { return data::outcomes::iterate(least, next).transform([](simd_ulong3) static {}); };
    return require(!work.needs_trial(work.cost()), [&] { return work.constrained ? next(least).transform([](const auto&) static {}) : grown(); });
}

auto Recorder::enqueue(const Work& work) -> std::expected<void, Failure> {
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

auto Recorder::crowded(const Work& work) const -> bool { return frame_->slot->in_flight.with(work.accesses) > memory_; }

auto Recorder::drain() -> std::expected<void, Failure> {
    return settle(0UZ).transform([&] { frame_->slot->in_flight = frame_->slot->own; });
}

auto Recorder::within_budget(const Work& work, simd_ulong3 first, simd_ulong3 part, double portion, bool whole) -> std::expected<void, Failure> {
    return begin().and_then([&] {
        auto& slot = *frame_->slot;
        const auto cost = work.cost();
        const auto amount = work.amount(part);
        const auto budget = static_cast<double>(std::min(pace_.command, pace_.timeout));
        const bool probing = !known(cost) || amount > cost.proven;
        const auto seconds = scheduling_cost_estimate(cost, amount);
        const bool divide = whole ? known(cost) && seconds > double{pace_.timeout} : scheduling_cost_permits(cost, amount, budget) == 0U || seconds > double{pace_.timeout};
        const auto halves = divide ? work.halves(part, known(cost)) : std::nullopt;
        const bool over_memory = !halves && crowded(work);
        const bool full = !slot.workloads.entries.empty() && (probing || over_memory || slot.workloads.predicted + seconds > budget);
        const bool waiting = over_memory && !sent_.empty();
        const auto split = [&](const Halves& cut) { return within_budget(work, first, cut.near, portion).and_then([&] { return within_budget(work, first + cut.step, cut.far, portion); }); };
        const auto again = [&] { return within_budget(work, first, part, portion, whole); };
        const auto account = [&] {
            slot.workloads.add(work.timing, amount, seconds);
            frame_->completes += portion * amount / work.amount(work.extent);
            return require(!probing && seconds <= budget, [&] { return submit(true); });
        };
        return halves ? split(*halves) : full ? submit().and_then(again) : waiting ? drain().and_then(again) : work.record(slot, first, part).and_then(account);
    });
}

auto Recorder::apart(const Work& work, double portion) -> std::expected<void, Failure> {
    return submit()
        .and_then([&] { return begin(); })
        .and_then([&] { return require(!crowded(work), [&] { return drain(); }); })
        .and_then([&] { return work.record(*frame_->slot, {}, work.extent); })
        .and_then([&] {
            frame_->completes += portion;
            return submit(true);
        });
}

auto Recorder::record(std::invocable auto operation) -> std::expected<void, Failure> {
    const auto contained = [&] {
        const auto result = contain(operation);
        const auto drains = [&] {
            frame_.reset();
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

auto Recorder::report(double share) const -> void {
    std::ranges::for_each(borrowed(submission_.share), [&](double& into) { std::atomic_ref<double>{into}.store(share, std::memory_order_relaxed); });
}

auto Recorder::proceeds() const -> std::expected<void, Failure> {
    return stopped(borrowed(submission_.cancelled)) ? failure(Cause::cancelled, "the caller stopped the work") : std::expected<void, Failure>{};
}

auto Recorder::begin() -> std::expected<void, Failure> {
    const auto opened = [&] {
        auto turn = std::make_unique<Turn>(state_->clock, pace_, borrowed(submission_.cancelled));
        const auto start = [&](std::shared_ptr<Command_slot> slot) {
            @autoreleasepool {
                return required([slot->allocator.device newCommandBuffer], "command memory ran out", Cause::out_of_memory).and_then([&](id<MTL4CommandBuffer> commands) {
                    std::ranges::for_each(sent_,
                        [&](const std::shared_ptr<Frame>& before) { std::ranges::for_each(before->slot->own.sizes, [&](const auto& entry) { slot->in_flight.add(entry.first, entry.second); }); });
                    frame_ = std::make_shared<Frame>(Frame{.slot = slot, .turn = std::move(turn), .trial = trial_});
                    slot->plans.append_range(submission_.retained);
                    [slot->allocator reset];
                    [commands beginCommandBufferWithAllocator:slot->allocator];
                    slot->commands = commands;
                    return slot->begin(Latest{.commands = commands});
                });
            }
        };
        return settle(most_waiting).and_then([&] { return turn->enter(); }).and_then([&] { return slot_of(state_); }).and_then(start);
    };
    return frame_ != nullptr ? outcome_ : opened();
}

auto Recorder::submit(bool settled) -> std::expected<void, Failure> {
    const auto send = [&] {
        const auto frame = std::exchange(frame_, nullptr);
        const auto state = state_;
        MTL4CommitOptions* const options = [MTL4CommitOptions new];
        [options addFeedbackHandler:^(id<MTL4CommitFeedback> feedback) {
            const auto start = feedback.GPUStartTime;
            frame->taken = frame->turn->land(start > 0.0 ? feedback.GPUEndTime - start : 0.0);
            frame->error = feedback.error;
            const auto fault = contain([&] -> std::expected<std::optional<Fault>, Failure> { return filled(frame->error).and_then(fault_of); }).value_or(std::nullopt);
            const auto refused = [](Fault cause) static { return cause == Fault::submissions_refused; };
            std::ranges::for_each(fault | std::views::filter(refused), [&](Fault) { state->revoked.store(true, std::memory_order_relaxed); });
            dispatch_group_notify(frame->returned, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                frame->slot->retire();
                dispatch_semaphore_signal(frame->ended);
            });
        }];
        frame->slot->end(settled);
        [frame->slot->commands endCommandBuffer];
        const id<MTL4CommandQueue> queue = state_->queue;
        sent_.push_back(frame);
        const auto enqueue = [&] {
            dispatch_group_async(frame->returned, state_->submissions, ^{
                frame->commit = contain([&] -> std::expected<void, Failure> {
                    const id<MTL4CommandBuffer> recorded = frame->slot->commands;
                    [queue commit:&recorded count:1U options:options];
                    return {};
                }).transform_error([&](Failure cause) {
                    frame->taken = frame->turn->land();
                    frame->slot->retire();
                    return cause;
                });
            });
            const bool overlaps = !settled && pace_.share >= scheduling_pace_most.share;
            const bool accepted = overlaps && dispatch_group_wait(frame->returned, deadline_after(std::max(0.0, frame->turn->left()))) == 0 && frame->commit;
            return settle(accepted ? most_waiting : 0UZ);
        };
        return contain([&] { return frame->turn->commit(); })
            .transform_error([&](Failure failure) {
                sent_.pop_back();
                return failure;
            })
            .and_then(enqueue);
    };
    return frame_ == nullptr ? settle(settled ? 0UZ : most_waiting) : settle(most_waiting).and_then(send);
}

auto Recorder::settle(std::size_t remaining) -> std::expected<void, Failure> {
    const auto land = [&](const Frame& frame) {
        sent_.pop_front();
        const auto& slot = *frame.slot;
        const auto [occupied, measured] = frame.taken;
        const auto outcome = frame.error != nil ? failure(frame.error, "the GPU stopped") : frame.commit;
        outcome_ = drained(outcome_, outcome.transform([&] {
            const auto elapsed = measured.or_else([&] { return slot.workloads.entries.size() == 1U && occupied > 0.0 ? std::optional{occupied} : std::nullopt; });
            std::ranges::for_each(elapsed, [&](double seconds) { slot.workloads.learn(seconds, frame.trial); });
            landed_ += frame.completes;
        }));
        report(std::fmin(landed_, until_));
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
        const auto completed = ready(waits ? left : 0.0) || (waits && ready(frame->turn->left())) ? borrowed(frame.get()) : std::nullopt;
        std::ranges::for_each(completed, land);
        return !completed && (waits || left <= 0.0)
                   ? failure(Cause::timed_out, std::format("the queue has not ended a command of this work after {} s, held by it or by what stands before it", pace_.timeout))
                   : std::expected<void, Failure>{};
    }).and_then([&] {
        return state_->revoked.load(std::memory_order_relaxed) ? failure(Cause::timed_out, "the system takes no more GPU work from this process after repeated faults")
                                                               : std::expected<void, Failure>{};
    });
    return drained(outcome_, landed);
}

}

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
    return state_->pipelines->known(exact).transform(&Pipeline::built);
}

auto Queue::prepare(std::span<const Kernel> kernels, std::optional<const std::uint32_t&> cancelled) const -> std::expected<void, Failure> { return state_->pipelines->ready(kernels, cancelled, true); }

auto Queue::pipeline(const Kernel& kernel) const -> std::expected<id<MTLComputePipelineState>, Failure> {
    return state_->pipelines->ready(std::span{&kernel, 1UZ}).and_then([&] { return state_->pipelines->known(kernel)->dispatched(); });
}

auto Queue::demand(std::span<const Step> steps) const -> std::expected<Demand, Failure> {
    return state_->works(steps).transform([](const std::vector<Work>& works) static { return scheduling::demand(works); });
}

auto Queue::prepare(std::span<const Step> steps, const Submission& submission) const -> std::expected<Demand, Failure> {
    const auto timeout = double{scheduling_pace_resolve(submission.pace).timeout};
    const auto prepared = [&](const std::vector<Work>& works) {
        const auto measure = [&] {
            Recorder recorder{state_, submission};
            return recorder.finish(recorder.attempt(works)).and_then([&] { return each(works, [&](const Work& work) { return work.admitted(timeout); }); });
        };
        return require(std::ranges::none_of(works, [](const Work& work) static { return work.needs_trial(work.cost()); }), measure).transform([&] { return scheduling::demand(works); });
    };
    return prepare(kernels_of(steps), borrowed(submission.cancelled)).and_then([&] { return state_->works(steps, timeout); }).and_then(prepared);
}

// --- [SUBMISSION]

auto Queue::perform(const std::function<std::expected<void, Failure>(Schedule&)>& record, const Submission& submission) const -> std::expected<void, Failure> {
    Recorder recorder{state_, submission};
    return recorder.finish(contain([&] { return std::invoke(record, recorder); }));
}

// --- [LENT_COMMANDS]

auto Queue::encode(std::span<const Step> steps, scheduling_commands& commands, std::shared_ptr<const void> backing) const -> Lent {
    commands.seconds = 0.0;
    const auto most = static_cast<double>(scheduling_pace_most.command);
    const auto limit = commands.longest > 0.0 ? std::fmin(commands.longest, most) : most;
    const auto conforms = [&](Protocol* protocol) -> bool { return [commands.current conformsToProtocol:protocol]; };
    const bool buffered = conforms(@protocol(MTLCommandBuffer));
    const bool earlier_pass = conforms(@protocol(MTLRenderCommandEncoder));
    const bool drawn_into = earlier_pass || conforms(@protocol(MTL4RenderCommandEncoder));
    NSMutableArray<id<NSObject>>* const objects = buffered ? nil : [NSMutableArray new];
    const auto write = [&](Commands into, std::span<const Piece> pieces, id<MTLFence> _Nullable fence) {
        return slot_of(state_).and_then([&](std::shared_ptr<Command_slot> slot) {
            slot->fence = fence;
            const auto buffer = buffered ? static_cast<id<MTLCommandBuffer>>(commands.current) : nil;
            slot->plans.push_back(backing);
            std::call_once(state_->counters, [&] { state_->stopwatch.emplace(device()); });
            slot->span = state_->stopwatch->take(into);
            const auto encode = [&](const Piece& piece) {
                const auto& work = piece.work.get();
                return work.record(*slot, piece.first, piece.part).transform([&] { slot->workloads.add(work.timing, piece.amount, piece.seconds.value_or(std::numeric_limits<double>::infinity())); });
            };
            const auto outcome = contain([&] { return slot->begin(std::move(into)).and_then([&] { return each(pieces, encode); }); });
            slot->end(true);
            const bool recorded = outcome.has_value();
            slot->completed = !buffered && recorded;
            buffered ? [buffer addCompletedHandler:^(id<MTLCommandBuffer> done) {
                slot->completed = recorded && done.status == MTLCommandBufferStatusCompleted;
            }]
                     : [objects addObject:static_cast<id<NSObject>>([^{
                           static_cast<void>(slot);
                       } copy])];
            return outcome;
        });
    };
    const auto renew = [&](const Lending& lending, Commands& into, id<MTLFence> _Nullable fence) {
        const auto fences = lending.kind == @protocol(MTLComputeCommandEncoder) ? filled(fence) : std::nullopt;
        std::ranges::for_each(fences, [&](id<MTLFence> held) { [static_cast<id<MTLComputeCommandEncoder>>(commands.current) updateFence:held]; });
        const id<NSObject> next = (__bridge id<NSObject>)commands.next(commands.context, std::exchange(commands.seconds, 0.0));
        return required<id<NSObject>>(next, "the caller lent no further command buffer", Cause::cancelled)
            .and_then([&](id<NSObject> given) { return lending.open(given, device()); })
            .transform([&](Commands opened) {
                std::ranges::for_each(fences, [&](id<MTLFence> held) { [static_cast<id<MTLComputeCommandEncoder>>(next) waitForFence:held]; });
                std::ranges::for_each(data::outcomes::alternative<Earlier>(opened), [&](Earlier& model) { model.continued = buffered; });
                commands.current = next;
                into = std::move(opened);
            });
    };
    const auto entered = [&](const Lending& lending, Commands into, std::span<const Piece> pieces, id<MTLFence> _Nullable fence) {
        std::size_t first{};
        const auto send = [&](std::size_t last) {
            const auto count = last - first;
            return write(std::move(into), pieces.subspan(std::exchange(first, last), count), fence);
        };
        const auto exceeds = [&] {
            const auto seconds = std::exchange(commands.seconds, 0.0);
            return failure(Cause::unsupported, std::format("the work needs an estimated {:.3g} ms, exceeding the single command budget of {:.3g} ms", seconds * 1.0e3, limit * 1.0e3));
        };
        return each(std::views::indices(pieces.size()), [&](std::size_t index) {
            const auto seconds = pieces[index].seconds.value_or(0.0);
            const bool full = commands.next != nullptr && index > first && commands.seconds + seconds > limit;
            return require(!full, [&] { return send(index).and_then([&] { return renew(lending, into, fence); }); }).transform([&] { commands.seconds += seconds; });
        }).and_then([&] {
              return require(drawn_into || commands.next != nullptr || commands.seconds <= limit, exceeds);
          }).and_then([&] { return send(pieces.size()); });
    };
    const auto compiled = [&](const std::vector<Kernel>& kernels) {
        const auto begin = [&] {
            state_->pipelines->begin(kernels);
            return std::expected<void, Failure>{};
        };
        return drawn_into ? state_->pipelines->ready(kernels) : begin();
    };
    const auto outcome = contain([&] {
        return valid({{.holds = drawn_into == (commands.attachments != nullptr), .reason = "a render encoder, and it alone, comes with the formats of its pass"},
                         {.holds = commands.attachments == nullptr || commands.attachments->color_formats[0] != 0U, .reason = "draws go into the first color attachment, which has no format"}})
            .and_then([&] { return lent(commands.current, steps); })
            .and_then([&](const Lending& lending) {
                return lending.open(commands.current, device()).and_then([&](Commands into) {
                    const auto refit = drawn_into ? fitted(steps, *commands.attachments, earlier_pass) : std::vector<Step>{};
                    const auto stated = drawn_into ? std::span<const Step>{refit} : steps;
                    return compiled(kernels_of(stated)).and_then([&] { return state_->works(stated); }).and_then([&](const std::vector<Work>& works) {
                        return pieces_of(works, limit, commands).and_then([&](const std::vector<Piece>& pieces) {
                            const bool ordered = buffered || (lending.kind == @protocol(MTLComputeCommandEncoder) && commands.next != nullptr);
                            const auto record = [&](id<MTLFence> _Nullable fence) { return entered(lending, std::move(into), pieces, fence); };
                            return ordered ? required([device() newFence], "no fence for command encoders", Cause::out_of_memory).and_then(record) : record(nil);
                        });
                    });
                });
            });
    });
    return {.outcome = outcome, .retained = objects};
}

auto Queue::encode(std::span<const Operation> operations, scheduling_commands& commands) const -> Lent {
    const bool passing = commands.attachments != nullptr;
    const bool marked = !passing && ![commands.current conformsToProtocol:@protocol(MTLComputeCommandEncoder)];
    auto recording = recorded(operations, marked, passing);
    auto made = recording ? encode(*recording, commands) : Lent{.outcome = std::unexpected{std::move(recording).error()}};
    made.outcome = followed(operations, std::move(made.outcome));
    return made;
}

// --- [INTERFACE]

extern "C" auto scheduling_clock_of(id<MTL4CommandQueue> queue) noexcept -> scheduling_clock* {
    NSMutableData* const held = scheduling_associated(queue, @selector(schedulingClock), ^{
        return scheduling_storage(sizeof(scheduling_clock));
    });
    return static_cast<scheduling_clock*>(held.mutableBytes);
}

}

#pragma clang assume_nonnull end
