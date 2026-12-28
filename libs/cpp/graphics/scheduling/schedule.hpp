#pragma once

#import <Metal/Metal.h>
#include <dispatch/dispatch.h>
#include <objc/objc.h>
#include <simd/simd.h>
#include <simd/vector_types.h>

#include <array>
#include <atomic>
#include <chrono>
#include <concepts>
#include <condition_variable>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <map>
#include <memory>
#include <mutex>
#include <optional>
#include <ranges>
#include <span>
#include <string_view>
#include <thread>
#include <utility>
#include <variant>
#include <vector>

#include "outcome.hpp"
#include "pace.h"
#include "pipelines.hpp"

#pragma clang assume_nonnull begin

namespace graphics::scheduling {

// --- [TYPES] ---------------------------------------------------------------------------

// --- [PASS_DESCRIPTORS]

struct Range {
    id<MTLBuffer> buffer;
    std::size_t offset{};
    std::size_t stride{};
};

struct Argument {
    std::size_t slot;
    std::variant<Range, std::vector<std::byte>, id<MTLAccelerationStructure>> value;
};

enum class Axes : std::uint8_t { none = 0U, x = 1U, y = 2U, xy = 3U, z = 4U, xz = 5U, yz = 6U, xyz = 7U };

struct Collective {};

struct Counted_grid {
    Range arguments;
    bool groups{true};
};

struct Group_memory {
    std::size_t slot;
    std::size_t bytes;
};

struct Pass {
    Kernel kernel;
    MTLSize grid{};
    MTLSize origin{};
    std::vector<id<MTLTexture> _Nullable> textures{};
    std::vector<Argument> arguments{};
    std::vector<id<MTLAllocation>> reached{};
    std::vector<id<MTLAllocation>> written{};
    std::optional<MTLSize> group{};
    std::size_t scratch{};
    std::vector<Group_memory> memory{};
    double weight{1.0};
    std::variant<Axes, Collective> partition{Axes::xyz};
    std::optional<Counted_grid> counted{};
    std::uint64_t workload{};
    std::shared_ptr<Timing> timing{};

    auto timing_for(const Pipeline& pipeline) const -> std::shared_ptr<Timing> { return timing ? timing : pipeline.timing(workload); }
};

struct Access {
    id<MTLAllocation> resource;
    bool written{};
};

struct Command {
    std::vector<Access> touched;
    std::function<void(id<MTL4ComputeCommandEncoder>)> encode;
    std::size_t bytes{};
};

struct Framework {
    std::vector<Access> touched;
    std::function<void(id<MTL4CommandBuffer>)> encode;
    id<MTLFence> _Nullable fence{};
};

struct Mapping {
    id<MTLTexture> texture;
    id<MTLHeap> _Nullable heap;
    std::vector<MTL4UpdateSparseTextureMappingOperation> tiles;
};

// --- [REQUIREMENTS]

struct Demand {
    double seconds{};
    double indivisible{};
    std::size_t unmeasured{};
    std::uint64_t together{};
    std::uint64_t largest{};

    auto fits(scheduling_pace pace) const -> bool;
};

// --- [COMMAND_SUBMISSION]

struct Command_slot;

struct Timeline {
    std::chrono::steady_clock::time_point (*now)() noexcept {std::chrono::steady_clock::now};
    const std::uint32_t* _Nullable cancelled{};
    double* _Nullable share{};
};

class Machine {
public:
    static auto open(std::unique_ptr<Pipelines> pipelines) -> std::expected<std::unique_ptr<Machine>, Failure>;

    auto device() const -> id<MTLDevice> { return pipelines_->device(); }

    auto pipelines() -> Pipelines& { return *pipelines_; }

    auto usage() const -> scheduling_usage;

private:
    friend class Schedule;

    static constexpr auto max_pending_buffers = 1UZ;

    explicit Machine(std::unique_ptr<Pipelines> pipelines)
        : pipelines_{std::move(pipelines)} {
        dispatch_queue_set_specific(submissions_, this, this, nullptr);
    }

    std::unique_ptr<Pipelines> pipelines_;
    std::array<std::shared_ptr<Command_slot>, max_pending_buffers + 1U> command_slots_{};
    std::size_t submitted_count_{};
    std::size_t completed_count_{};
    __weak id<MTL4CommandQueue> _Nullable last_queue_{};
    dispatch_queue_t submissions_{dispatch_queue_create(nullptr, DISPATCH_QUEUE_SERIAL)};
    std::thread::id owner_{};
    std::map<std::uint64_t, bool> line_{};
    std::uint64_t arrivals_{};
    std::uint64_t turns_{};
    std::condition_variable available_{};
    std::shared_ptr<Timing> transfer_cost_{std::make_shared<Timing>()};
    bool submissions_revoked_{};
    scheduling_usage usage_{};
    mutable std::mutex state_mutex_{};
};

class Schedule {
public:
    Schedule(Machine& machine, id<MTL4CommandQueue> queue, scheduling_pace pace = scheduling_pace_shared, id _Nullable backing = nil, Timeline timeline = {}, std::optional<std::uint64_t> memory = {});

    ~Schedule();

    Schedule(Schedule&&) = delete;

    auto run(const Pass& pass) -> std::expected<void, Failure>;
    auto run(std::span<const Pass> passes) -> std::expected<void, Failure>;
    auto run(const Command& command) -> std::expected<void, Failure>;
    auto run(const Framework& framework) -> std::expected<void, Failure>;
    auto run(const Mapping& mapping) -> std::expected<void, Failure>;
    auto copy(id<MTLTexture> from, id<MTLTexture> into) -> std::expected<void, Failure>;
    auto fill(Range range, std::uint8_t value = 0U) -> std::expected<void, Failure>;
    auto finish(std::expected<void, Failure> recorded = {}) -> std::expected<void, Failure>;

    auto finish(std::invocable auto work) -> std::expected<void, Failure> { return finish(contain(std::move(work))); }

private:
    struct Release {
        auto operator()(Machine* machine) const noexcept -> void;
    };

    struct Step;
    struct Transfer;

    auto step(std::span<const Access> accesses, std::shared_ptr<Timing> timing = {}) -> Step;
    auto encode_partition(const Step& step, const Pass& pass, const Pipeline& pipeline, simd_ulong3 group, simd_ulong3 origin, simd_ulong3 extent) -> std::expected<void, Failure>;
    auto encode_transfer(const Transfer& transfer, NSRange part) -> std::expected<void, Failure>;
    auto encode_within_budget(const Step& step, double work, std::invocable auto encode, std::function<std::expected<void, Failure>()> split = {}) -> std::expected<void, Failure>;
    auto encode_in_separate_buffer(const Step& step, std::invocable auto encode) -> std::expected<void, Failure>;
    auto record(std::invocable auto operation) -> std::expected<void, Failure>;
    auto abandon() -> void;

    auto proceeds() const -> std::expected<void, Failure>;
    auto claim(bool resting) -> std::expected<void, Failure>;
    auto begin() -> std::expected<void, Failure>;
    auto submit(bool settled = false) -> std::expected<void, Failure>;
    auto release(std::size_t remaining) -> std::expected<void, Failure>;
    auto settle(std::size_t remaining) -> std::expected<void, Failure>;
    auto crowded(const Step& step) const -> bool;
    auto drain() -> std::expected<void, Failure>;

    Machine& machine_;
    id<MTL4CommandQueue> queue_;
    NSMutableData* clock_;
    std::unique_ptr<Machine, Release> turn_{};
    std::shared_ptr<std::expected<void, Failure>> completion_result_{std::make_shared<std::expected<void, Failure>>()};
    std::shared_ptr<Command_slot> frame_{};
    id _Nullable backing_;
    Timeline timeline_;
    scheduling_pace pace_{};
    std::uint64_t memory_;
    std::size_t steps_{};
    std::atomic_flag recording_{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Value>
    requires std::is_trivially_copyable_v<Value>
auto bytes(const Value& value) -> std::vector<std::byte> {
    return std::as_bytes(std::span{&value, 1UZ}) | std::ranges::to<std::vector>();
}

template <std::convertible_to<id> Encoder, std::invocable<Encoder> Operation>
auto with_encoder(Encoder _Nullable encoder, std::string_view subject, Operation encode) -> std::expected<void, Failure> {
    @try {
        return encoder != nil ? std::invoke(std::move(encode), encoder) : failure(nil, subject);
    } @finally {
        [encoder endEncoding];
    }
}

auto aliases(id<MTLAllocation> _Nullable first, id<MTLAllocation> _Nullable second) -> bool;

auto demand(Pipelines& pipelines, std::span<const Pass> passes) -> std::expected<Demand, Failure>;

auto load(Pipelines& pipelines, std::span<const Pass> passes, scheduling_pace pace) -> double;

auto encoded(Pipelines& pipelines, std::span<const Pass> passes, id<MTLComputeCommandEncoder> encoder, NSMutableSet<id<MTLAllocation>>* _Nullable retained = nil) -> std::expected<void, Failure>;

auto encoded(Pipelines& pipelines, std::span<const Pass> passes, id<MTL4ComputeCommandEncoder> encoder) -> std::expected<std::shared_ptr<const void>, Failure>;

}

#pragma clang assume_nonnull end
