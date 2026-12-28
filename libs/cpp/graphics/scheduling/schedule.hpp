#pragma once

#include <Metal/Metal.h>
#include <dispatch/dispatch.h>
#include <simd/simd.h>

#include <array>
#include <atomic>
#include <chrono>
#include <concepts>
#include <condition_variable>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <map>
#include <memory>
#include <mutex>
#include <ranges>
#include <set>
#include <span>
#include <thread>

#include "outcome.hpp"
#include "pace.h"
#include "pipelines.hpp"
#include "queue.hpp"
#include "status.h"
#include "timing.hpp"

#pragma clang assume_nonnull begin

namespace graphics::scheduling {

// --- [TYPES] ---------------------------------------------------------------------------

struct Command_slot;

struct Transfer;

class Machine {
public:
    static auto open(std::unique_ptr<Pipelines> pipelines) -> std::expected<std::unique_ptr<Machine>, Failure>;

    auto device() const -> id<MTLDevice> { return pipelines_->device(); }

    auto pipelines() -> Pipelines& { return *pipelines_; }

    auto usage() const -> scheduling_usage;

private:
    friend class Queue;
    friend class Schedule::Recorder;

    static constexpr auto max_pending_buffers = 1UZ;

    explicit Machine(std::unique_ptr<Pipelines> pipelines);

    std::unique_ptr<Pipelines> pipelines_;
    std::array<std::shared_ptr<Command_slot>, max_pending_buffers + 1U> command_slots_{};
    std::size_t submitted_count_{};
    std::size_t completed_count_{};
    __weak id<MTL4CommandQueue> _Nullable last_queue_{};
    id<MTLSharedEvent> reached_{};
    dispatch_queue_t submissions_{dispatch_queue_create(nullptr, DISPATCH_QUEUE_SERIAL)};
    std::thread::id owner_{};
    std::set<std::uint64_t> line_{};
    std::uint64_t arrivals_{};
    std::uint64_t turns_{};
    std::condition_variable available_{};
    std::shared_ptr<Timing> transfer_cost_{std::make_shared<Timing>()};
    bool submissions_revoked_{};
    scheduling_usage usage_{};
    mutable std::mutex state_mutex_{};
};

class Schedule::Recorder {
public:
    Recorder(Machine& machine, id<MTL4CommandQueue> queue, const Submission& submission, std::chrono::steady_clock::time_point (&now)() noexcept = std::chrono::steady_clock::now);

    ~Recorder();

    Recorder(Recorder&&) = delete;

    auto run(std::span<const Pass> passes, Portion portion) -> std::expected<void, Failure>;
    auto run(std::span<const Step> steps, Portion portion) -> std::expected<void, Failure>;
    auto attempt(std::span<const Step> steps) -> std::expected<void, Failure>;
    auto wait() -> std::expected<void, Failure>;
    auto finish(std::expected<void, Failure> recorded) -> std::expected<void, Failure>;

private:
    struct Release {
        auto operator()(Machine* machine) const noexcept -> void;
    };

    struct Charge;

    auto attempt(const Pass& pass) -> std::expected<void, Failure>;
    auto attempt(const Drawing& drawing) -> std::expected<void, Failure>;
    auto grow(const Timing& timing, simd_ulong3 least, simd_ulong3 whole, std::invocable<simd_ulong3> auto run) -> std::expected<void, Failure>;

    auto pipeline_of(const Kernel& kernel) -> const Pipeline&;
    auto charge(std::span<const Access> accesses, std::shared_ptr<Timing> timing, double work) -> Charge;

    auto perform(std::ranges::random_access_range auto steps, Portion portion) -> std::expected<void, Failure>;

    auto encode(const Pass& pass) -> std::expected<void, Failure>;
    auto encode(const Step& step) -> std::expected<void, Failure>;
    auto encode(const Command& command) -> std::expected<void, Failure>;
    auto encode(const Framework& framework) -> std::expected<void, Failure>;
    auto encode(const Mapping& mapping) -> std::expected<void, Failure>;
    auto encode(const Drawing& drawing) -> std::expected<void, Failure>;

    auto encode_partition(const Charge& charge, const Pass& pass, const Pipeline& pipeline, simd_ulong3 group, simd_ulong3 origin, simd_ulong3 extent) -> std::expected<void, Failure>;
    auto encode_transfer(const Charge& charge, const Transfer& transfer, NSRange part) -> std::expected<void, Failure>;
    auto encode_within_budget(const Charge& charge, double work, std::invocable auto operation, std::function<std::expected<void, Failure>()> split = {}) -> std::expected<void, Failure>;
    auto encode_in_separate_buffer(const Charge& charge, std::invocable auto operation) -> std::expected<void, Failure>;
    auto record(std::invocable auto operation) -> std::expected<void, Failure>;
    auto abandon() -> void;

    auto proceeds() const -> std::expected<void, Failure>;
    auto claim(bool draining) -> std::expected<void, Failure>;
    auto begin() -> std::expected<void, Failure>;
    auto submit(bool settled = false) -> std::expected<void, Failure>;
    auto release(std::size_t remaining) -> std::expected<void, Failure>;
    auto settle(std::size_t remaining) -> std::expected<void, Failure>;
    auto crowded(const Charge& charge) const -> bool;
    auto drain() -> std::expected<void, Failure>;
    auto report(double share) -> void;

    Machine& machine_;
    id<MTL4CommandQueue> queue_;
    std::shared_ptr<scheduling_clock> clock_;
    std::unique_ptr<Machine, Release> turn_{};
    std::shared_ptr<std::expected<void, Failure>> completion_result_{std::make_shared<std::expected<void, Failure>>()};
    std::shared_ptr<Command_slot> frame_{};
    Submission submission_;
    std::chrono::steady_clock::time_point (*now_)() noexcept;
    std::uint64_t memory_;
    std::size_t charges_{};
    double portion_{};
    double landed_{};
    double until_{1.0};
    std::map<Kernel, Pipeline> pipelines_{};
    scheduling_pace pace_{};
    std::atomic_flag recording_{};
    bool trial_{};
};

}

#pragma clang assume_nonnull end
