#include "schedule.hpp"

#include <objc/runtime.h>

#include <algorithm>
#include <cmath>
#include <format>

#include "encoding.hpp"
#include "queue.hpp"

#pragma clang assume_nonnull begin

namespace graphics::scheduling {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto clock_of(id<MTL4CommandQueue> queue, std::chrono::steady_clock::time_point (&now)() noexcept) -> Clock {
    const void* const key = sel_registerName(SCHEDULING_CLOCK);
    const auto attached = [&] {
        NSMutableData* const made = [NSMutableData dataWithLength:sizeof(scheduling_clock)];
        objc_setAssociatedObject(queue, key, made, OBJC_ASSOCIATION_RETAIN);
        return made;
    };
    @synchronized(queue) {
        NSMutableData* const found = objc_getAssociatedObject(queue, key);
        NSMutableData* const held = found != nil ? found : attached();
        return Clock{std::shared_ptr<scheduling_clock>{static_cast<scheduling_clock*>(held.mutableBytes), [held](scheduling_clock*) { static_cast<void>(held); }}, now};
    }
}

auto deadline_after(double seconds) -> dispatch_time_t { return dispatch_time(DISPATCH_TIME_NOW, static_cast<std::int64_t>(seconds * static_cast<double>(NSEC_PER_SEC))); }

auto steady_duration(double seconds) -> std::chrono::steady_clock::duration { return std::chrono::duration_cast<std::chrono::steady_clock::duration>(std::chrono::duration<double>{seconds}); }

}

// --- [MACHINE] -------------------------------------------------------------------------

Machine::Machine(std::unique_ptr<Pipelines> pipelines)
    : pipelines_{std::move(pipelines)} {
    dispatch_queue_set_specific(submissions_, this, this, nullptr);
}

auto Machine::open(std::unique_ptr<Pipelines> pipelines) -> std::expected<std::unique_ptr<Machine>, Failure> {
    const auto device = pipelines->device();
    std::unique_ptr<Machine> made{new Machine{std::move(pipelines)}};
    const auto numbered =
        required<id<MTLSharedEvent>>([device newSharedEvent], nil, "command memory ran out", Cause::out_of_memory).transform([&](id<MTLSharedEvent> reached) { made->reached_ = reached; });
    const auto slotted = [&] {
        return data::outcomes::each(made->command_slots_, [&](std::shared_ptr<Command_slot>& place) {
            return Command_slot::open(device).and_then([&](std::unique_ptr<Command_slot> slot) -> std::expected<void, Failure> {
                const id<MTL4CommandAllocator> allocator = [device newCommandAllocator];
                const id<MTL4CommandBuffer> commands = [device newCommandBuffer];
                place = std::move(slot);
                place->allocator = allocator;
                place->commands = commands;
                return allocator != nil && commands != nil ? std::expected<void, Failure>{} : failure(Cause::out_of_memory, "command memory ran out");
            });
        });
    };
    return numbered.and_then(slotted).transform([&] { return std::move(made); });
}

auto Machine::usage() const -> scheduling_usage {
    const std::unique_lock counting{state_mutex_};
    return usage_;
}

// --- [SCHEDULES] -----------------------------------------------------------------------

struct Schedule::Recorder::Charge {
    std::vector<Storage> accesses;
    std::shared_ptr<Timing> timing;
    double portion{};
    double work{};
};

Schedule::Recorder::Recorder(Machine& machine, id<MTL4CommandQueue> queue, const Submission& submission, std::chrono::steady_clock::time_point (&now)() noexcept)
    : machine_{machine},
      queue_{queue},
      clock_{clock_of(queue, now)},
      submission_{submission},
      now_{&now},
      memory_{submission.memory > 0U ? submission.memory : machine.device().recommendedMaxWorkingSetSize},
      pace_{normalized_pace(submission.pace)} {}

Schedule::Recorder::~Recorder() { abandon(); }

auto Schedule::Recorder::Release::operator()(Machine* const machine) const noexcept -> void {
    {
        const std::unique_lock held{machine->state_mutex_};
        machine->owner_ = {};
        ++machine->turns_;
    }
    machine->available_.notify_all();
}

auto Schedule::Recorder::abandon() -> void {
    std::ranges::for_each(data::outcomes::borrowed(std::to_address(frame_)), [](Command_slot& frame) static {
        [frame.encoder endEncoding];
        [frame.commands endCommandBuffer];
        frame.retire();
        frame.clear();
    });
    frame_.reset();
}

auto Schedule::Recorder::pipeline_of(const Kernel& kernel) -> const Pipeline& { return pipelines_.try_emplace(kernel, *machine_.pipelines().known(kernel)).first->second; }

auto Schedule::Recorder::charge(std::span<const Access> accesses, std::shared_ptr<Timing> timing, double work) -> Charge {
    return {.accesses = storages(accesses, ++charges_), .timing = std::move(timing), .portion = std::exchange(portion_, 0.0), .work = work};
}

auto Schedule::Recorder::report(double share) -> void {
    std::ranges::for_each(data::outcomes::borrowed(submission_.share), [&](double& into) { std::atomic_ref<double>{into}.store(share, std::memory_order_relaxed); });
}

// --- [STEPS]

auto Schedule::Recorder::perform(std::ranges::random_access_range auto steps, Portion portion) -> std::expected<void, Failure> {
    return record([&] {
        auto& pipelines = machine_.pipelines();
        const auto kernels = kernels_of(steps);
        landed_ = std::fmax(landed_, portion.first);
        until_ = portion.last;
        const bool known = std::ranges::all_of(kernels, [&](const Kernel& kernel) { return pipelines.known(kernel).has_value(); });
        const auto ready = [&] { return pipelines.ready(kernels, data::outcomes::borrowed(submission_.cancelled)); };
        return (known ? std::expected<void, Failure>{} : submit()).and_then(ready).and_then([&] {
            const auto measured = submission_.share == nullptr
                                      ? std::vector<double>{}
                                      : steps | std::views::transform([&](const auto& step) { return expected_seconds(pipelines, machine_.transfer_cost_, step); }) | std::ranges::to<std::vector>();
            const auto whole = std::ranges::fold_left(measured, 0.0, std::plus{});
            return data::outcomes::each(std::views::enumerate(steps), [&](const auto& entry) {
                const auto& [index, step] = entry;
                portion_ = whole > 0.0 ? (portion.last - portion.first) * measured[static_cast<std::size_t>(index)] / whole : 0.0;
                return encode(step);
            });
        });
    });
}

auto Schedule::Recorder::run(std::span<const Pass> passes, Portion portion) -> std::expected<void, Failure> { return perform(passes, portion); }

auto Schedule::Recorder::run(std::span<const Step> steps, Portion portion) -> std::expected<void, Failure> { return perform(steps, portion); }

auto Schedule::Recorder::encode(const Step& step) -> std::expected<void, Failure> {
    const auto moved = [&](const Transfer& transfer) {
        return transfer.units == 0U ? std::expected<void, Failure>{}
                                    : encode_transfer(charge(transfer.touched, machine_.transfer_cost_, static_cast<double>(transfer.bytes)), transfer, NSMakeRange(0U, transfer.units));
    };
    return step.visit<std::expected<void, Failure>>(data::outcomes::Overloaded{
        [&](const Fill& fill) { return transfer_of(fill).and_then(moved); },
        [&](const Copy& copy) { return transfer_of(copy).and_then(moved); },
        [&](const data::outcomes::One_of<Pass, Command, Framework, Mapping, Drawing> auto& work) { return encode(work); }
    });
}

auto Schedule::Recorder::encode(const Pass& pass) -> std::expected<void, Failure> {
    const auto dispatched = [&] {
        const auto& pipeline = pipeline_of(pass.kernel);
        return threadgroup_size(pass, pipeline).and_then([&](simd_ulong3 group) {
            const auto extent = extent_of(pass);
            const auto work = dispatch_work(pipeline.state(), group, extent, pass.weight);
            return encode_partition(charge(accesses_of(pass, pipeline), pipeline.timing(pass.workload), work), pass, pipeline, group, grid_dimensions(pass.origin), extent);
        });
    };
    return nonempty(pass) ? dispatched() : std::expected<void, Failure>{};
}

auto Schedule::Recorder::encode_partition(const Charge& charge, const Pass& pass, const Pipeline& pipeline, simd_ulong3 group, simd_ulong3 origin, simd_ulong3 extent) -> std::expected<void, Failure> {
    const auto work = dispatch_work(pipeline.state(), group, extent, pass.weight);
    const auto axes = divisible_axes(pass, pipeline);
    const auto permitted = [&](std::size_t side) { return ((axes >> side) & 1U) != 0U; };
    const bool chosen = pass.group || pipeline.needs_scratch() || simd_all(grid_dimensions(pipeline.state().requiredThreadsPerThreadgroup) > 0U);
    const bool multiple = std::ranges::any_of(std::views::indices(3UZ), [&](std::size_t side) { return permitted(side) && extent[side] > group[side]; });
    const auto grain = chosen || multiple || !charge.timing->read().known() ? group : simd_ulong3{pipeline.state().threadExecutionWidth, 1U, 1U};
    const simd_ulong3 cuts = (extent - 1U) / grain;
    const auto cut_count = [&](std::size_t side) { return permitted(side) ? cuts[side] : 0U; };
    const auto axis = std::ranges::max(std::views::indices(3UZ), {}, cut_count);
    const auto split = [&] {
        simd_ulong3 first{};
        first[axis] = (cuts[axis] + 1U) / 2U * grain[axis];
        auto near = extent;
        near[axis] = first[axis];
        return encode_partition(charge, pass, pipeline, group, origin, near).and_then([&] { return encode_partition(charge, pass, pipeline, group, origin + first, extent - first); });
    };
    const auto dispatched = [&] { return frame_->dispatch(pass, pipeline, charge.accesses, group, origin, extent); };
    return cut_count(axis) > 0U ? encode_within_budget(charge, work, dispatched, std::cref(split)) : encode_within_budget(charge, work, dispatched);
}

auto Schedule::Recorder::attempt(std::span<const Step> steps) -> std::expected<void, Failure> {
    trial_ = true;
    const auto drawings = [&] {
        return data::outcomes::each(
            steps | std::views::transform([](const Step& step) static { return drawing_of(step); }) | std::views::join, [&](const Drawing& drawing) { return attempt(drawing); });
    };
    return record([&] { return data::outcomes::each(passes_of(steps), [&](const Pass& pass) { return attempt(pass); }).and_then(drawings); });
}

auto Schedule::Recorder::grow(const Timing& timing, simd_ulong3 least, simd_ulong3 whole, std::invocable<simd_ulong3> auto run) -> std::expected<void, Failure> {
    constexpr auto telling_share = 0.125;
    const auto next = [&](simd_ulong3 part) {
        return std::invoke(run, part).and_then([&] { return submit(true); }).transform([&] {
            const bool tells = simd_equal(part, whole) || timing.tried().seconds >= telling_share * static_cast<double>(pace_.command);
            return tells ? std::nullopt : std::optional{simd_min(whole, part * 2U)};
        });
    };
    return data::outcomes::iterate(simd_min(least, whole), next).transform([](simd_ulong3) static {});
}

auto Schedule::Recorder::attempt(const Pass& pass) -> std::expected<void, Failure> {
    const auto& pipeline = pipeline_of(pass.kernel);
    const auto timing = pipeline.timing(pass.workload);
    const auto grown_from = [&](simd_ulong3 group) {
        const auto extent = extent_of(pass);
        const auto axes = divisible_axes(pass, pipeline);
        const simd_ulong3 permitted{axes & 1U, (axes >> 1U) & 1U, (axes >> 2U) & 1U};
        const auto touched = charge(accesses_of(pass, pipeline), timing, dispatch_work(pipeline.state(), group, extent, pass.weight));
        const auto run_middle = [&](simd_ulong3 part) {
            const simd_ulong3 first = (extent - part) / 2U / group * group;
            const auto dispatched = [&] { return frame_->dispatch(pass, pipeline, touched.accesses, group, grid_dimensions(pass.origin) + first, part); };
            return encode_within_budget(touched, dispatch_work(pipeline.state(), group, part, pass.weight), dispatched);
        };
        return grow(*timing, group * permitted + extent * (1U - permitted), extent, run_middle);
    };
    return timing->read().known() ? std::expected<void, Failure>{} : threadgroup_size(pass, pipeline).and_then(grown_from);
}

auto Schedule::Recorder::attempt(const Drawing& drawing) -> std::expected<void, Failure> {
    constexpr simd_ulong3 least{64U, 64U, 1U};
    const auto& pipelines = machine_.pipelines();
    const auto grown = [&] {
        const auto timing = timing_of(pipelines, drawing);
        const auto extent = extent_of(drawing);
        const auto touched = charge(accesses_of(drawing), timing, work_of(drawing, extent));
        const auto run_middle = [&](simd_ulong3 part) { return encode_within_budget(touched, work_of(drawing, part), [&] { return frame_->draw(pipelines, drawing, touched.accesses, part); }); };
        return timing->read().known() ? std::expected<void, Failure>{} : grow(*timing, least, extent, run_middle);
    };
    return valid_drawing(drawing).and_then(grown);
}

auto Schedule::Recorder::encode_transfer(const Charge& charge, const Transfer& transfer, NSRange part) -> std::expected<void, Failure> {
    const auto work = static_cast<double>(transfer.bytes) * static_cast<double>(part.length) / static_cast<double>(transfer.units);
    const auto split = [&] {
        const auto near = part.length / 2U;
        return encode_transfer(charge, transfer, NSMakeRange(part.location, near)).and_then([&] { return encode_transfer(charge, transfer, NSMakeRange(part.location + near, part.length - near)); });
    };
    const auto moved = [&] -> std::expected<void, Failure> {
        frame_->order(charge.accesses);
        transfer.encode(frame_->encoder, part);
        return {};
    };
    return part.length > 1U ? encode_within_budget(charge, work, moved, std::cref(split)) : encode_within_budget(charge, work, moved);
}

auto Schedule::Recorder::encode(const Command& command) -> std::expected<void, Failure> {
    const auto touched = charge(command.touched, machine_.transfer_cost_, static_cast<double>(command.bytes));
    const auto lent = [&] -> std::expected<void, Failure> {
        frame_->order(touched.accesses);
        frame_->encodings.emplace_back(std::bind_front(command.encode, frame_->encoder))();
        return {};
    };
    return command.bytes == 0U ? encode_in_separate_buffer(touched, lent) : encode_within_budget(touched, static_cast<double>(command.bytes), lent);
}

auto Schedule::Recorder::encode(const Framework& framework) -> std::expected<void, Failure> {
    const auto touched = charge(framework.touched, {}, 0.0);
    return encode_in_separate_buffer(touched, [&] { return frame_->lend(framework, touched.accesses); });
}

auto Schedule::Recorder::encode(const Drawing& drawing) -> std::expected<void, Failure> {
    const auto drawn = [&] {
        const auto& pipelines = machine_.pipelines();
        const auto extent = extent_of(drawing);
        const auto work = work_of(drawing, extent);
        const auto touched = charge(accesses_of(drawing), timing_of(pipelines, drawing), work);
        return encode_within_budget(touched, work, [&] { return frame_->draw(pipelines, drawing, touched.accesses, extent); });
    };
    return valid_drawing(drawing).and_then(drawn);
}

auto Schedule::Recorder::encode(const Mapping& mapping) -> std::expected<void, Failure> {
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
    const auto ordered = [&] {
        return submit().and_then([&] { return proceeds(); }).and_then([&] { return claim(false); }).and_then(update).and_then([&] { return release(Machine::max_pending_buffers); });
    };
    return mapping.tiles.empty() ? std::expected<void, Failure>{} : ordered();
}

auto Schedule::Recorder::wait() -> std::expected<void, Failure> {
    return record([&] { return frame_ != nullptr ? submit(true) : claim(true).and_then([&] { return release(0UZ); }); });
}

auto Schedule::Recorder::finish(std::expected<void, Failure> recorded) -> std::expected<void, Failure> {
    return record([&] { return std::move(recorded); }).and_then([&] { return wait(); }).transform([&] {
        machine_.pipelines().save();
        report(until_);
    });
}

// --- [BUDGET]

auto Schedule::Recorder::crowded(const Charge& charge) const -> bool { return frame_->in_flight.with(charge.accesses) > memory_; }

auto Schedule::Recorder::drain() -> std::expected<void, Failure> {
    return settle(0UZ).transform([&] { frame_->in_flight = frame_->own; });
}

auto Schedule::Recorder::encode_within_budget(const Charge& charge, double work, std::invocable auto operation, std::function<std::expected<void, Failure>()> split) -> std::expected<void, Failure> {
    return begin().and_then([&] {
        const auto cost = charge.timing->read();
        const auto predicted = cost.estimate(work);
        const auto budget = static_cast<double>(pace_.command);
        const bool probing = !cost.known() || work > cost.proven;
        const bool full = !frame_->workloads.entries.empty() && (probing || crowded(charge) || frame_->workloads.predicted + predicted > budget);
        const bool waiting = crowded(charge) && machine_.submitted_count_ != machine_.completed_count_;
        const auto again = [&] { return encode_within_budget(charge, work, operation, split); };
        const auto account = [&] {
            frame_->workloads.add(charge.timing, work);
            frame_->completes += charge.portion * work / charge.work;
            return probing ? submit(true) : std::expected<void, Failure>{};
        };
        return split && !cost.permits(work, budget) ? split() : full ? submit().and_then(again) : waiting ? drain().and_then(again) : operation().and_then(account);
    });
}

auto Schedule::Recorder::encode_in_separate_buffer(const Charge& charge, std::invocable auto operation) -> std::expected<void, Failure> {
    const auto alone = [&] { return crowded(charge) ? drain() : std::expected<void, Failure>{}; };
    return submit().and_then([&] { return begin(); }).and_then(alone).and_then(operation).and_then([&] {
        frame_->completes += charge.portion;
        return submit();
    });
}

// --- [RECORDING]

auto Schedule::Recorder::record(std::invocable auto operation) -> std::expected<void, Failure> {
    const auto contained = [&] {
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
        return owner ? contained() : failure(Cause::invalid, "the open schedule belongs to another thread");
    });
}

// --- [TURNS]

auto Schedule::Recorder::proceeds() const -> std::expected<void, Failure> {
    return stopped(data::outcomes::borrowed(submission_.cancelled)) ? failure(Cause::cancelled, "the caller stopped the work") : std::expected<void, Failure>{};
}

auto Schedule::Recorder::claim(bool draining) -> std::expected<void, Failure> {
    struct Wait {
        std::uint64_t turn;
        std::chrono::steady_clock::time_point deadline;
    };

    const auto acquire = [&] {
        const auto thread = std::this_thread::get_id();
        const auto until = [&] { return now_() + steady_duration(static_cast<double>(pace_.timeout)); };
        std::unique_lock held{machine_.state_mutex_};
        const auto wait = [&] {
            const auto place = machine_.arrivals_++;
            machine_.line_.insert(place);
            const auto ready = [&] { return machine_.owner_ == std::thread::id{} && *machine_.line_.begin() == place; };
            const auto waited = data::outcomes::iterate(Wait{.turn = machine_.turns_, .deadline = until()}, [&](const Wait& prior) -> std::expected<std::optional<Wait>, Failure> {
                const bool open = machine_.available_.wait_for(held, steady_duration(static_cast<double>(pace_.command)), ready);
                const bool same = machine_.owner_ != std::thread::id{} && machine_.turns_ == prior.turn;
                const bool stuck = same && now_() >= prior.deadline;
                return open                                                                    ? std::expected<std::optional<Wait>, Failure>{std::nullopt}
                       : !draining && stopped(data::outcomes::borrowed(submission_.cancelled)) ? failure(Cause::cancelled, "the caller stopped the work")
                       : stuck ? failure(Cause::interrupted, std::format("another schedule of this machine kept its command open for {} s", pace_.timeout))
                               : std::expected<std::optional<Wait>, Failure>{same ? prior : Wait{.turn = machine_.turns_, .deadline = until()}};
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

auto Schedule::Recorder::begin() -> std::expected<void, Failure> {
    const auto reset = [&](Turn entered) {
        const auto slots = machine_.command_slots_.size();
        frame_ = machine_.command_slots_[machine_.submitted_count_ % slots];
        frame_->completion_result = completion_result_;
        frame_->pace = pace_;
        frame_->trial = trial_;
        frame_->queue = queue_;
        frame_->clock = clock_;
        frame_->turn = std::move(entered);
        frame_->backing = submission_.retained;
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
    const auto opened = [&](Turn entered) { return claim(false).and_then(prior).and_then([&] { return reset(std::move(entered)); }); };
    return frame_ != nullptr ? *completion_result_ : proceeds().and_then([&] { return clock_.enter(pace_, data::outcomes::borrowed(submission_.cancelled)); }).and_then(opened);
}

auto Schedule::Recorder::submit(bool settled) -> std::expected<void, Failure> {
    const auto send = [&] {
        const auto frame = frame_;
        const auto now = now_;
        const id<MTL4CommandBuffer> commands = frame->commands;
        MTL4CommitOptions* const options = [MTL4CommitOptions new];
        [options addFeedbackHandler:^(id<MTL4CommitFeedback> feedback) {
            frame->completed = now();
            const auto start = feedback.GPUStartTime;
            const auto elapsed = feedback.GPUEndTime - start;
            const auto wall = std::chrono::duration<double>(frame->completed - frame->submitted).count();
            frame->seconds = start > 0.0 && elapsed > 0.0 && elapsed <= wall ? std::optional{elapsed} : std::nullopt;
            const auto measured = frame->seconds.transform([](double seconds) static { return steady_duration(seconds); });
            frame->occupied = std::chrono::duration<double>(frame->turn->land(frame->completed, measured)).count();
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
        frame->place = machine_.submitted_count_ + 1U;
        const id<MTLSharedEvent> reached = machine_.reached_;
        dispatch_group_async(frame->commit_returned, machine_.submissions_, ^{
            frame->commit_result = contain([&] -> std::expected<void, Failure> {
                const id<MTL4CommandBuffer> recorded = frame->commands;
                [frame->queue signalEvent:reached value:frame->place];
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
    return frame_ == nullptr ? std::expected<void, Failure>{} : settle(Machine::max_pending_buffers).and_then([&] { return frame_->turn->commit(); }).and_then(send);
}

auto Schedule::Recorder::release(std::size_t remaining) -> std::expected<void, Failure> {
    const auto owned = std::move(turn_);
    return settle(remaining);
}

auto Schedule::Recorder::settle(std::size_t remaining) -> std::expected<void, Failure> {
    const auto patience = static_cast<double>(pace_.timeout);
    const auto land = [&](Command_slot& frame) {
        const auto outcome = frame.error != nil ? failure(frame.error, "the GPU stopped") : frame.commit_result;
        const auto alone = frame.workloads.entries.size() == 1U && frame.occupied > 0.0 ? std::optional{frame.occupied} : std::nullopt;
        const auto observed = frame.seconds ? frame.seconds : alone;
        *frame.completion_result = drained(*frame.completion_result, outcome.transform([&] { std::ranges::for_each(observed, [&](double elapsed) { frame.workloads.learn(elapsed, frame.trial); }); }));
        landed_ += outcome && frame.completion_result == completion_result_ ? frame.completes : 0.0;
        report(std::fmin(landed_, until_));
        machine_.submissions_revoked_ = machine_.submissions_revoked_ || fault_of(frame.error) == Fault::submissions_refused;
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
        const auto deadline = std::max(frame.submitted, frame.clock->completed()) + steady_duration(patience);
        const auto left = std::chrono::duration<double>(deadline - now_()).count();
        const bool wait = pending - index > remaining;
        const auto until = wait && left > 0.0 ? deadline_after(left) : DISPATCH_TIME_NOW;
        const bool completed = dispatch_group_wait(frame.commit_returned, until) == 0 && (!frame.commit_result || dispatch_semaphore_wait(frame.gpu_completed, until) == 0);
        frame.timed_out = !completed && (wait || left <= 0.0);
        const auto overdue = [&] {
            const bool started = machine_.reached_.signaledValue >= frame.place;
            return std::format("{} for {} s", started ? "the GPU has run one command of this work" : "other work has held the GPU, with a command of this work waiting behind it,", pace_.timeout);
        };
        return frame.timed_out ? failure(Cause::timed_out, overdue()) : completed ? land(frame) : std::expected<void, Failure>{};
    }).and_then([&] {
        return machine_.submissions_revoked_ ? failure(Cause::timed_out, "the system takes no more GPU work from this process after repeated faults") : std::expected<void, Failure>{};
    });
    return drained(*completion_result_, landed);
}

// --- [RECORDING_INTERFACE] -------------------------------------------------------------

auto Schedule::run(std::span<const Pass> passes, Portion portion) -> std::expected<void, Failure> { return recorder_.run(passes, portion); }

auto Schedule::run(std::span<const Step> steps, Portion portion) -> std::expected<void, Failure> { return recorder_.run(steps, portion); }

auto Schedule::wait() -> std::expected<void, Failure> { return recorder_.wait(); }

}

#pragma clang assume_nonnull end
