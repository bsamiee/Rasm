#include "queue.hpp"

#include <dispatch/dispatch.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <bit>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <cstdint>
#include <format>
#include <functional>
#include <mutex>
#include <ranges>
#include <set>
#include <thread>
#include <utility>
#include <variant>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/overloaded.hpp"
#include "data/outcomes/traversal.hpp"
#include "encoding.hpp"
#include "timing.h"
#include "timing.hpp"

#pragma clang assume_nonnull begin

namespace graphics::scheduling {

using data::outcomes::borrowed;
using data::outcomes::each;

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

    auto elapsed(NSUInteger first, bool latest) const -> std::optional<double> {
        const auto range = NSMakeRange(first, 2U);
        NSData* const resolved = latest ? [heap_ resolveCounterRange:range] : [samples_ resolveCounterRange:range];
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

struct Lending {
    Stopwatch stopwatch;
    id<MTLFence> _Nullable fence;
    std::mutex lock{};
    std::vector<std::unique_ptr<Command_slot>> free{};

    explicit Lending(id<MTLDevice> device)
        : stopwatch{device}, fence{[device newFence]} {}
};

struct Sent {
    std::shared_ptr<std::expected<void, Failure>> outcome{};
    std::unique_ptr<Turn> turn{};
    id<NSObject> _Nullable backing{};
    std::uint64_t place{};
    double completes{};
    Taken taken{};
    NSError* _Nullable error{};
    std::expected<void, Failure> commit{};
    bool trial{};
    bool timed_out{};
};

struct Frame {
    std::unique_ptr<Command_slot> slot;
    id<MTL4CommandAllocator> allocator;
    id<MTL4CommandBuffer> commands;
    dispatch_group_t returned{dispatch_group_create()};
    dispatch_semaphore_t ended{dispatch_semaphore_create(0)};
    Sent sent{};
};

}

struct Queue::State {
    id<MTL4CommandQueue> queue;
    std::unique_ptr<Pipelines> pipelines;
    scheduling_memory memory;
    std::shared_ptr<scheduling_clock> clock;
    std::shared_ptr<Lending> lending;
    id<MTLSharedEvent> reached;
    std::array<std::shared_ptr<Frame>, most_waiting + 1U> frames;
    std::shared_ptr<Timing> transfers{std::make_shared<Timing>()};
    dispatch_queue_t submissions{dispatch_queue_create(nullptr, DISPATCH_QUEUE_SERIAL)};
    std::size_t submitted{};
    std::size_t completed{};
    bool revoked{};
    std::thread::id owner{};
    std::set<std::uint64_t> line{};
    std::uint64_t arrivals{};
    std::uint64_t turns{};
    scheduling_usage usage{};
    std::condition_variable available{};
    mutable std::mutex lock{};

    auto works(const auto& steps) const -> std::expected<std::vector<Work>, Failure> {
        return data::outcomes::traverse(steps, [this](const auto& step) { return work_of(*pipelines, transfers, step); });
    }
};

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto deadline_after(double seconds) -> dispatch_time_t { return dispatch_time(DISPATCH_TIME_NOW, static_cast<std::int64_t>(seconds * static_cast<double>(NSEC_PER_SEC))); }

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

auto framed(id<MTLDevice> device) -> std::expected<std::shared_ptr<Frame>, Failure> {
    return Command_slot::open(device).and_then([&](std::unique_ptr<Command_slot> slot) {
        const id<MTL4CommandAllocator> allocator = [device newCommandAllocator];
        const id<MTL4CommandBuffer> commands = [device newCommandBuffer];
        const auto made = std::make_shared<Frame>(Frame{.slot = std::move(slot), .allocator = allocator, .commands = commands});
        return allocator != nil && commands != nil ? std::expected<std::shared_ptr<Frame>, Failure>{made} : failure(Cause::out_of_memory, "command memory ran out");
    });
}

auto pooled(const std::shared_ptr<Lending>& lending, id<MTLDevice> device) -> std::expected<std::shared_ptr<Command_slot>, Failure> {
    auto taken = [&] {
        const std::unique_lock held{lending->lock};
        auto found = lending->free.empty() ? nullptr : std::move(lending->free.back());
        lending->free.resize(lending->free.size() - (found != nullptr ? 1U : 0U));
        return found;
    }();
    return (taken != nullptr ? std::expected<std::unique_ptr<Command_slot>, Failure>{std::move(taken)} : Command_slot::open(device)).transform([&](std::unique_ptr<Command_slot> owned) {
        return std::shared_ptr<Command_slot>{owned.release(), [lending](Command_slot* returned) {
                                                 returned->retire();
                                                 returned->clear();
                                                 const std::unique_lock held{lending->lock};
                                                 lending->free.emplace_back(returned);
                                             }};
    });
}

// --- [RECORDING]

class Recorder final : public Schedule {
public:
    Recorder(Queue::State& state, const Submission& submission)
        : state_{state},
          submission_{submission},
          memory_{submission.memory > 0U ? submission.memory : state.queue.device.recommendedMaxWorkingSetSize},
          pace_{scheduling_pace_resolve(submission.pace)} {}

    ~Recorder() override { abandon(); }

    auto run(std::span<const Pass> passes, Portion portion) -> std::expected<void, Failure> override { return perform(passes, portion); }

    auto run(std::span<const Step> steps, Portion portion) -> std::expected<void, Failure> override { return perform(steps, portion); }

    auto wait() -> std::expected<void, Failure> override {
        return record([&] { return frame_ != nullptr ? submit(true) : claim(true).and_then([&] { return release(0UZ); }); });
    }

    auto attempt(std::span<const Step> steps) -> std::expected<void, Failure> {
        constexpr auto open = [](const Work& work) static { return work.tried && work.encode != nullptr; };
        trial_ = true;
        return record(
            [&] { return state_.works(steps).and_then([&](const std::vector<Work>& works) { return each(works | std::views::filter(open), [&](const Work& work) { return grow(work); }); }); });
    }

    auto finish(std::expected<void, Failure> recorded) -> std::expected<void, Failure> {
        return record([&] { return std::move(recorded); }).and_then([&] { return wait(); }).transform([&] {
            state_.pipelines->save();
            report(until_);
        });
    }

private:
    struct Release {
        auto operator()(Queue::State* const state) const noexcept -> void {
            {
                const std::unique_lock held{state->lock};
                state->owner = {};
                ++state->turns;
            }
            state->available.notify_all();
        }
    };

    struct Charge {
        const Work& work;
        std::vector<Storage> accesses;
        double portion;
    };

    // --- [STEPS]

    auto perform(const auto& steps, Portion portion) -> std::expected<void, Failure> {
        return record([&] {
            auto& pipelines = *state_.pipelines;
            const auto kernels = kernels_of(steps);
            landed_ = std::fmax(landed_, portion.first);
            until_ = portion.last;
            const bool ready = std::ranges::all_of(kernels, [&](const Kernel& kernel) { return pipelines.known(kernel).has_value(); });
            return (ready ? std::expected<void, Failure>{} : submit())
                .and_then([&] { return pipelines.ready(kernels, borrowed(submission_.cancelled)); })
                .and_then([&] { return state_.works(steps); })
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
        const Charge charge{.work = work, .accesses = storages(work.touched, ++charges_), .portion = portion};
        return work.enqueue ? enqueue(work) : !work.encode ? std::expected<void, Failure>{} : work.timing == nullptr ? apart(charge) : divide(charge, {}, work.extent);
    }

    auto divide(const Charge& charge, simd_ulong3 first, simd_ulong3 part) -> std::expected<void, Failure> {
        const auto& work = charge.work;
        const auto grain = simd_any(part > work.grain) || !known(work.timing->read()) ? work.grain : work.finest;
        const simd_ulong3 cuts = (part - 1U) / grain;
        const auto axis = std::ranges::max(std::views::indices(3UZ), {}, [&](std::size_t side) { return cuts[side]; });
        const auto split = [&] {
            simd_ulong3 step{};
            step[axis] = (cuts[axis] + 1U) / 2U * grain[axis];
            auto near = part;
            near[axis] = step[axis];
            return divide(charge, first, near).and_then([&] { return divide(charge, first + step, part - step); });
        };
        return cuts[axis] > 0U ? within_budget(charge, first, part, split) : within_budget(charge, first, part);
    }

    auto grow(const Work& work) -> std::expected<void, Failure> {
        constexpr auto telling_share = 0.125;
        const Charge charge{.work = work, .accesses = storages(work.touched, ++charges_), .portion = 0.0};
        const auto next = [&](simd_ulong3 part) {
            const simd_ulong3 first = (work.extent - part) / 2U / work.grain * work.grain;
            return within_budget(charge, first, part).and_then([&] { return submit(true); }).transform([&] {
                const bool tells = simd_equal(part, work.extent) || work.timing->tried().seconds >= telling_share * static_cast<double>(pace_.command);
                return tells ? std::nullopt : std::optional{simd_min(work.extent, part * 2U)};
            });
        };
        const auto grown = [&] { return data::outcomes::iterate(simd_min(work.least, work.extent), next).transform([](simd_ulong3) static {}); };
        return known(work.timing->read()) ? std::expected<void, Failure>{} : grown();
    }

    auto enqueue(const Work& work) -> std::expected<void, Failure> {
        const auto update = [&] {
            const dispatch_group_t returned = dispatch_group_create();
            const auto outcome = std::make_shared<std::expected<void, Failure>>();
            const id<MTL4CommandQueue> queue = state_.queue;
            const auto stated = work.enqueue;
            dispatch_group_async(returned, state_.submissions, ^{
                *outcome = contain([&] -> std::expected<void, Failure> {
                    stated(queue);
                    return {};
                });
            });
            const bool answered = dispatch_group_wait(returned, deadline_after(static_cast<double>(pace_.timeout))) == 0;
            return answered ? *outcome : failure(Cause::timed_out, std::format("the queue has not taken a change of sparse tiles after {} s", pace_.timeout));
        };
        return submit().and_then([&] { return proceeds(); }).and_then([&] { return claim(false); }).and_then(update).and_then([&] { return release(most_waiting); });
    }

    // --- [BUDGET]

    auto crowded(const Charge& charge) const -> bool { return frame_->slot->in_flight.with(charge.accesses) > memory_; }

    auto drain() -> std::expected<void, Failure> {
        return settle(0UZ).transform([&] { frame_->slot->in_flight = frame_->slot->own; });
    }

    auto within_budget(const Charge& charge, simd_ulong3 first, simd_ulong3 part, const std::function<std::expected<void, Failure>()>& split = {}) -> std::expected<void, Failure> {
        return begin().and_then([&] {
            const auto& work = charge.work;
            auto& slot = *frame_->slot;
            const auto cost = work.timing->read();
            const auto amount = work.amount(part);
            const auto budget = static_cast<double>(pace_.command);
            const bool probing = !known(cost) || amount > cost.proven;
            const bool full = !slot.workloads.entries.empty() && (probing || crowded(charge) || slot.workloads.predicted + scheduling_cost_estimate(cost, amount) > budget);
            const bool waiting = crowded(charge) && state_.submitted != state_.completed;
            const auto again = [&] { return within_budget(charge, first, part, split); };
            const auto account = [&] {
                slot.workloads.add(work.timing, amount);
                frame_->sent.completes += charge.portion * amount / work.amount(work.extent);
                return probing ? submit(true) : std::expected<void, Failure>{};
            };
            return split && scheduling_cost_permits(cost, amount, budget) == 0U ? split()
                   : full                                                       ? submit().and_then(again)
                   : waiting                                                    ? drain().and_then(again)
                                                                                : work.encode(slot, charge.accesses, first, part).and_then(account);
        });
    }

    auto apart(const Charge& charge) -> std::expected<void, Failure> {
        return submit()
            .and_then([&] { return begin(); })
            .and_then([&] { return crowded(charge) ? drain() : std::expected<void, Failure>{}; })
            .and_then([&] { return charge.work.encode(*frame_->slot, charge.accesses, {}, charge.work.extent); })
            .and_then([&] {
                frame_->sent.completes += charge.portion;
                return submit();
            });
    }

    // --- [OWNERSHIP]

    auto record(std::invocable auto operation) -> std::expected<void, Failure> {
        const auto contained = [&] {
            auto result = contain(operation);
            const auto failed = [&] {
                abandon();
                const bool pending = outcome_.use_count() > 1 && result.error().cause != Cause::timed_out;
                const auto completion = pending ? claim(true).and_then([&] { return release(0UZ); }) : std::expected<void, Failure>{};
                turn_.reset();
                const bool outstanding = !completion && outcome_.use_count() > 1;
                return drained(result, outstanding ? failure(Cause::timed_out, completion.error().message) : completion);
            };
            return !result && (turn_ || outcome_.use_count() > 1) ? failed() : std::move(result);
        };
        const auto entered = [&] {
            constexpr auto release = [](std::atomic_flag* flag) static { flag->clear(std::memory_order_release); };
            const std::unique_ptr<std::atomic_flag, decltype(release)> held{&recording_, release};
            const bool owner = !turn_ || state_.owner == std::this_thread::get_id();
            return owner ? contained() : failure(Cause::invalid, "the open schedule belongs to another thread");
        };
        return recording_.test_and_set(std::memory_order_acquire) ? failure(Cause::invalid, "a schedule cannot be entered again while it records") : entered();
    }

    auto abandon() -> void {
        std::ranges::for_each(borrowed(std::to_address(std::exchange(frame_, nullptr))), [](Frame& frame) static {
            frame.slot->retire();
            [frame.commands endCommandBuffer];
            frame.slot->clear();
            frame.sent = {};
        });
    }

    auto report(double share) -> void {
        std::ranges::for_each(borrowed(submission_.share), [&](double& into) { std::atomic_ref<double>{into}.store(share, std::memory_order_relaxed); });
    }

    auto proceeds() const -> std::expected<void, Failure> {
        return stopped(borrowed(submission_.cancelled)) ? failure(Cause::cancelled, "the caller stopped the work") : std::expected<void, Failure>{};
    }

    auto claim(bool draining) -> std::expected<void, Failure> {
        struct Wait {
            std::uint64_t turn;
            std::chrono::steady_clock::time_point deadline;
        };

        const auto acquire = [&] {
            const auto thread = std::this_thread::get_id();
            const auto until = [&] { return std::chrono::steady_clock::now() + std::chrono::duration_cast<std::chrono::steady_clock::duration>(std::chrono::duration<float>{pace_.timeout}); };
            std::unique_lock held{state_.lock};
            const auto wait = [&] {
                const auto place = state_.arrivals++;
                state_.line.insert(place);
                const auto ready = [&] { return state_.owner == std::thread::id{} && *state_.line.begin() == place; };
                const auto waited = data::outcomes::iterate(Wait{.turn = state_.turns, .deadline = until()}, [&](const Wait& prior) -> std::expected<std::optional<Wait>, Failure> {
                    const bool open = state_.available.wait_for(held, std::chrono::duration<float>{pace_.command}, ready);
                    const bool same = state_.owner != std::thread::id{} && state_.turns == prior.turn;
                    const bool stuck = same && std::chrono::steady_clock::now() >= prior.deadline;
                    return open                                                    ? std::expected<std::optional<Wait>, Failure>{std::nullopt}
                           : !draining && stopped(borrowed(submission_.cancelled)) ? failure(Cause::cancelled, "the caller stopped the work")
                           : stuck ? failure(Cause::interrupted, std::format("another schedule of this library kept its command open for {} s", pace_.timeout))
                                   : std::expected<std::optional<Wait>, Failure>{same ? prior : Wait{.turn = state_.turns, .deadline = until()}};
                });
                state_.line.erase(place);
                return waited.transform([](const Wait&) static {});
            };
            const bool reentered = dispatch_get_specific(&state_) != nullptr || state_.owner == thread;
            const auto claimed = (reentered ? failure(Cause::invalid, "the calling thread already has a schedule open on this queue") : wait()).transform([&] {
                state_.owner = thread;
                turn_.reset(&state_);
            });
            state_.available.notify_all();
            return claimed;
        };
        return turn_ ? std::expected<void, Failure>{} : acquire();
    }

    // --- [SUBMISSION]

    auto begin() -> std::expected<void, Failure> {
        const auto reset = [&](std::unique_ptr<Turn> entered) {
            frame_ = state_.frames[state_.submitted % state_.frames.size()];
            frame_->sent = {.outcome = outcome_, .turn = std::move(entered), .backing = submission_.retained, .trial = trial_};
            std::ranges::for_each(std::views::iota(state_.completed, state_.submitted), [&](std::size_t index) {
                std::ranges::for_each(state_.frames[index % state_.frames.size()]->slot->own.sizes, [&](const auto& entry) { frame_->slot->in_flight.add(entry.first, entry.second); });
            });
            [frame_->allocator reset];
            [frame_->commands beginCommandBufferWithAllocator:frame_->allocator];
            @autoreleasepool {
                return frame_->slot->begin(Latest{.commands = frame_->commands});
            }
        };
        const auto prior = [&] {
            const bool ordered = state_.submitted != state_.completed && !state_.frames[state_.completed % state_.frames.size()]->sent.timed_out;
            return settle(ordered ? most_waiting : 0UZ);
        };
        const auto opened = [&] {
            auto turn = std::make_unique<Turn>(state_.clock, pace_, borrowed(submission_.cancelled));
            return turn->enter().and_then([&] { return claim(false); }).and_then(prior).and_then([&] { return reset(std::move(turn)); });
        };
        return frame_ != nullptr ? *outcome_ : opened();
    }

    auto submit(bool settled = false) -> std::expected<void, Failure> {
        const auto send = [&] {
            const auto frame = std::exchange(frame_, nullptr);
            MTL4CommitOptions* const options = [MTL4CommitOptions new];
            [options addFeedbackHandler:^(id<MTL4CommitFeedback> feedback) {
                const auto start = feedback.GPUStartTime;
                frame->sent.taken = frame->sent.turn->land(std::chrono::steady_clock::now(), start > 0.0 ? feedback.GPUEndTime - start : 0.0);
                frame->sent.error = feedback.error;
                dispatch_group_notify(frame->returned, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                    frame->slot->retire();
                    frame->sent.backing = nil;
                    dispatch_semaphore_signal(frame->ended);
                });
            }];
            frame->slot->end();
            [frame->commands endCommandBuffer];
            frame->sent.place = state_.submitted + 1U;
            const id<MTL4CommandQueue> queue = state_.queue;
            const id<MTLSharedEvent> reached = state_.reached;
            dispatch_group_async(frame->returned, state_.submissions, ^{
                frame->sent.commit = contain([&] -> std::expected<void, Failure> {
                    const id<MTL4CommandBuffer> recorded = frame->commands;
                    [queue signalEvent:reached value:frame->sent.place];
                    [queue commit:&recorded count:1U options:options];
                    return {};
                }).transform_error([&](Failure cause) {
                    frame->slot->retire();
                    return cause;
                });
            });
            ++state_.submitted;
            const bool overlap = !settled && pace_.share >= scheduling_pace_most.share;
            const bool accepted = dispatch_group_wait(frame->returned, deadline_after(static_cast<double>(pace_.timeout))) == 0 && frame->sent.commit;
            return release(accepted && overlap ? most_waiting : 0UZ);
        };
        return frame_ == nullptr ? std::expected<void, Failure>{} : settle(most_waiting).and_then([&] { return frame_->sent.turn->commit(); }).and_then(send);
    }

    auto release(std::size_t remaining) -> std::expected<void, Failure> {
        const auto owned = std::move(turn_);
        return settle(remaining);
    }

    auto settle(std::size_t remaining) -> std::expected<void, Failure> {
        const auto land = [&](Frame& frame) {
            auto& slot = *frame.slot;
            const auto& sent = frame.sent;
            const auto outcome = sent.error != nil ? failure(sent.error, "the GPU stopped") : sent.commit;
            const auto alone = slot.workloads.entries.size() == 1U && sent.taken.occupied > 0.0 ? std::optional{sent.taken.occupied} : std::nullopt;
            const auto observed = sent.taken.measured ? sent.taken.measured : alone;
            *sent.outcome = drained(*sent.outcome, outcome.transform([&] { std::ranges::for_each(observed, [&](double elapsed) { slot.workloads.learn(elapsed, sent.trial); }); }));
            landed_ += outcome && sent.outcome == outcome_ ? sent.completes : 0.0;
            report(std::fmin(landed_, until_));
            state_.revoked = state_.revoked || fault_of(sent.error) == Fault::submissions_refused;
            ++state_.completed;
            {
                const auto took = sent.taken.measured.value_or(0.0);
                const std::unique_lock counting{state_.lock};
                const auto& [longest, seconds, peak] = state_.usage;
                state_.usage = {.longest = std::max(longest, took), .seconds = seconds + took, .peak = std::max(peak, slot.in_flight.bytes)};
            }
            slot.clear();
            frame.sent = {};
            return std::expected<void, Failure>{};
        };
        const auto pending = state_.submitted - state_.completed;
        const auto landed = each(std::views::indices(pending), [&](std::size_t index) -> std::expected<void, Failure> {
            auto& frame = *state_.frames[state_.completed % state_.frames.size()];
            const auto left = std::chrono::duration<double>(frame.sent.turn->due() - std::chrono::steady_clock::now()).count();
            const bool wait = pending - index > remaining;
            const auto until = wait && left > 0.0 ? deadline_after(left) : DISPATCH_TIME_NOW;
            const bool completed = dispatch_group_wait(frame.returned, until) == 0 && (!frame.sent.commit || dispatch_semaphore_wait(frame.ended, until) == 0);
            frame.sent.timed_out = !completed && (wait || left <= 0.0);
            const auto overdue = [&] {
                const bool started = state_.reached.signaledValue >= frame.sent.place;
                return std::format("{} for {} s", started ? "the GPU has run one command of this work" : "other work has held the GPU, with a command of this work waiting behind it,", pace_.timeout);
            };
            return frame.sent.timed_out ? failure(Cause::timed_out, overdue()) : completed ? land(frame) : std::expected<void, Failure>{};
        }).and_then([&] { return state_.revoked ? failure(Cause::timed_out, "the system takes no more GPU work from this process after repeated faults") : std::expected<void, Failure>{}; });
        return drained(*outcome_, landed);
    }

    Queue::State& state_;
    std::unique_ptr<Queue::State, Release> turn_{};
    std::shared_ptr<std::expected<void, Failure>> outcome_{std::make_shared<std::expected<void, Failure>>()};
    std::shared_ptr<Frame> frame_{};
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

// --- [SCHEDULES] -----------------------------------------------------------------------

Schedule::~Schedule() = default;

// --- [OPENING] -------------------------------------------------------------------------

auto Queue::open(id<MTL4CommandQueue> queue, const Opening& opening) -> std::expected<std::shared_ptr<Queue>, Failure> {
    const id<MTLDevice> device = queue.device;
    return Pipelines::open(device, opening.archives, opening.layout).and_then([&](std::unique_ptr<Pipelines> pipelines) {
        const auto add = [&](id<MTLLibrary> library) { return pipelines->add(library); };
        return each(opening.shaders, [&](const scheduling_shaders& shaders) { return loaded(device, shaders).and_then(add); })
            .and_then([&] { return each(opening.libraries, add); })
            .and_then([&] { return data::outcomes::traverse(std::views::indices(most_waiting + 1U), [&](std::size_t) { return framed(device); }); })
            .and_then([&](std::vector<std::shared_ptr<Frame>> frames) {
                const id<MTLSharedEvent> numbered = [device newSharedEvent];
                return required<id<MTLSharedEvent>>(numbered, nil, "command memory ran out", Cause::out_of_memory).transform([&](id<MTLSharedEvent> reached) {
                    const std::shared_ptr<State> state{new State{
                        .queue = queue,
                        .pipelines = std::move(pipelines),
                        .memory = opening.memory,
                        .clock = {scheduling_clock_of(queue), [queue](scheduling_clock*) { static_cast<void>(queue); }},
                        .lending = std::make_shared<Lending>(device),
                        .reached = reached,
                        .frames = {frames.front(), frames.back()}
                    }};
                    dispatch_queue_set_specific(state->submissions, state.get(), state.get(), nullptr);
                    return std::make_shared<Queue>(state);
                });
            });
    });
}

auto Queue::device() const -> id<MTLDevice> { return state_->queue.device; }

auto Queue::compiler() const -> id<MTL4Compiler> { return state_->pipelines->compiler(); }

auto Queue::memory() const -> Memory { return {device(), state_->memory}; }

auto Queue::usage() const -> scheduling_usage {
    const std::unique_lock held{state_->lock};
    return state_->usage;
}

auto Queue::library(const std::string& function) const -> id<MTLLibrary> _Nullable { return state_->pipelines->library(function); }

auto Queue::add(const scheduling_shaders& shaders) const -> std::expected<id<MTLLibrary>, Failure> { return loaded(device(), shaders); }

// --- [PIPELINES] -----------------------------------------------------------------------

auto Queue::begin(std::span<const Kernel> kernels) const -> void { state_->pipelines->begin(kernels); }

auto Queue::built(const Kernel& kernel) const -> std::optional<Built> {
    auto exact = kernel;
    exact.omitted.reset();
    return state_->pipelines->known(exact).transform([](const Pipeline& found) static { return Built{.took = found.built()}; });
}

auto Queue::prepare(std::span<const Kernel> kernels, std::optional<const std::uint32_t&> cancelled) const -> std::expected<void, Failure> { return state_->pipelines->prepare(kernels, cancelled); }

auto Queue::pipeline(const Kernel& kernel) const -> std::expected<id<MTLComputePipelineState>, Failure> {
    return valid({{.holds = !kernel.raster, .reason = "a draw has no compute pipeline"}}).and_then([&] { return state_->pipelines->find(kernel); }).transform([](const Pipeline& found) static {
        return found.state();
    });
}

auto Queue::demand(std::span<const Step> steps) const -> std::expected<Demand, Failure> {
    return state_->works(steps).transform([](const std::vector<Work>& works) static { return scheduling::demand(works); });
}

auto Queue::prepare(std::span<const Step> steps, const Submission& submission) const -> std::expected<Demand, Failure> {
    const auto tried = [&](const Demand& needed) {
        const auto run = [&] {
            Recorder recorder{*state_, submission};
            return recorder.finish(recorder.attempt(steps)).and_then([&] { return demand(steps); });
        };
        return needed.unmeasured == 0U ? std::expected<Demand, Failure>{needed} : run();
    };
    return prepare(kernels_of(steps), borrowed(submission.cancelled)).and_then([&] { return demand(steps); }).and_then(tried);
}

// --- [SUBMISSION] ----------------------------------------------------------------------

auto Queue::perform(const std::function<std::expected<void, Failure>(Schedule&)>& record, const Submission& submission) const -> std::expected<void, Failure> {
    Recorder recorder{*state_, submission};
    return recorder.finish(contain([&] { return std::invoke(record, recorder); }));
}

// --- [LENT_COMMANDS] -------------------------------------------------------------------

auto Queue::encode(std::span<const Step> steps, scheduling_commands& commands, std::shared_ptr<const void> backing) const -> Lent {
    const auto most = static_cast<double>(scheduling_pace_most.command);
    const auto limit = commands.longest > 0.0 ? std::fmin(commands.longest, most) : most;
    const auto lending = state_->lending;
    const auto conforms = [&](Protocol* protocol) -> bool { return [commands.current conformsToProtocol:protocol]; };
    const bool buffered = conforms(@protocol(MTLCommandBuffer));
    const bool earlier_pass = conforms(@protocol(MTLRenderCommandEncoder));
    const bool drawn_into = earlier_pass || conforms(@protocol(MTL4RenderCommandEncoder));
    NSMutableArray<id<NSObject>>* const objects = [NSMutableArray new];
    const auto write = [&](std::span<const Step> part, std::span<const Work> works) {
        const auto recorded = [&](Commands into, const std::shared_ptr<Command_slot>& slot) {
            const bool latest = std::holds_alternative<Latest>(into);
            const auto clocked = into.visit<bool>(data::outcomes::Overloaded{
                [&](Latest& model) {
                    model.heap = lending->stopwatch.heap();
                    return model.heap != nil && model.pass == nil;
                },
                [&](Earlier& model) {
                    model.samples = lending->stopwatch.samples();
                    return model.samples != nil && model.commands != nil;
                }
            });
            slot->fence = lending->fence;
            slot->span = clocked ? lending->stopwatch.take() : std::nullopt;
            const auto landed = [lending, slot, backing, latest](bool ended) {
                std::ranges::for_each(slot->span, [&](NSUInteger first) {
                    const auto elapsed = ended ? lending->stopwatch.elapsed(first, latest) : std::nullopt;
                    std::ranges::for_each(elapsed, [&](double seconds) { slot->workloads.learn(seconds); });
                    lending->stopwatch.give(first);
                });
            };
            const auto handled = [&] {
                [static_cast<id<MTLCommandBuffer>>(commands.current) addCompletedHandler:^(id<MTLCommandBuffer> done) {
                    landed(done.status == MTLCommandBufferStatusCompleted);
                }];
            };
            const auto handed = [&] {
                const std::shared_ptr<const void> kept{nullptr, [landed](const void*) { landed(true); }};
                [objects addObject:static_cast<id<NSObject>>([^{
                    static_cast<void>(kept);
                } copy])];
            };
            buffered ? handled() : handed();
            const auto outcome = slot->begin(std::move(into)).and_then([&] {
                return each(std::views::enumerate(works), [&](const auto& row) {
                    const auto& [index, work] = row;
                    const auto encoded = [&] {
                        return work.encode(*slot, storages(work.touched, static_cast<std::size_t>(index) + 1U), {}, work.extent).transform([&] {
                            std::ranges::for_each(borrowed(work.timing.get()), [&](Timing&) { slot->workloads.add(work.timing, work.amount(work.extent)); });
                        });
                    };
                    return work.encode ? encoded() : std::expected<void, Failure>{};
                });
            });
            slot->end();
            return outcome;
        };
        return lent(commands.current, part).and_then([&](const Commands& into) {
            return pooled(lending, device()).and_then([&](const std::shared_ptr<Command_slot>& slot) { return recorded(into, slot); });
        });
    };
    const auto renew = [&] -> std::expected<void, Failure> {
        const id<NSObject> next = (__bridge id<NSObject>)commands.next(commands.context, std::exchange(commands.seconds, 0.0));
        commands.current = next != nil ? next : commands.current;
        return next != nil ? std::expected<void, Failure>{} : failure(Cause::cancelled, "the caller lent no further command buffer");
    };
    const auto entered = [&](std::span<const Step> stated, std::span<const Work> works) {
        std::size_t first{};
        commands.seconds = 0.0;
        const auto send = [&](std::size_t last) {
            const auto part = works.subspan(first, last - first);
            const auto needed = scheduling::demand(part);
            return valid({{.holds = drawn_into || needed.fits({.command = static_cast<float>(limit)}), .cause = Cause::unsupported, .reason = "the work takes longer than one command may"}})
                .and_then([&] { return write(stated.subspan(std::exchange(first, last), part.size()), part); });
        };
        return valid({{.holds = drawn_into || scheduling::demand(works).unmeasured == 0U,
                         .cause = Cause::unsupported,
                         .reason = "a pass has never run on this device. Prepare the work or run it once before recording"}})
            .and_then([&] {
                return each(std::views::enumerate(works), [&](const auto& row) {
                    const auto& [at, work] = row;
                    const auto index = static_cast<std::size_t>(at);
                    const auto seconds = scheduling::demand(std::span{&work, 1UZ}).seconds;
                    const bool full = commands.next != nullptr && index > first && commands.seconds + seconds > limit;
                    return (full ? send(index).and_then(renew) : std::expected<void, Failure>{}).transform([&] { commands.seconds += seconds; });
                });
            })
            .and_then([&] { return send(works.size()); });
    };
    const auto outcome = contain([&] {
        const auto refit = commands.attachments != nullptr ? fitted(steps, *commands.attachments, earlier_pass) : std::vector<Step>{};
        const std::span<const Step> stated = commands.attachments != nullptr ? std::span<const Step>{refit} : steps;
        return valid({{.holds = drawn_into == (commands.attachments != nullptr), .reason = "a render encoder, and it alone, comes with the formats of its pass"},
                         {.holds = commands.attachments == nullptr || commands.attachments->color_formats[0] != 0U, .reason = "draws go into the first color attachment, which has no format"}})
            .and_then([&] { return state_->pipelines->ready(kernels_of(stated)); })
            .and_then([&] { return state_->works(stated); })
            .and_then([&](const std::vector<Work>& works) { return entered(stated, works); });
    });
    return {.outcome = outcome, .retained = buffered ? nil : objects};
}

}

#pragma clang assume_nonnull end
