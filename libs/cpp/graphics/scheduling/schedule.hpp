#pragma once

#include <Metal/MTLTypes.h>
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
#include <memory>
#include <mutex>
#include <optional>
#include <ranges>
#include <span>
#include <stop_token>
#include <string_view>
#include <thread>
#include <utility>
#include <variant>
#include <vector>

#include "graphics/pacing/pace.h"
#include "graphics/scheduling/outcome.hpp"
#include "graphics/scheduling/pipelines.hpp"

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

enum class Axes : std::uint8_t { x = 1U, y = 2U, xy = 3U, z = 4U, xz = 5U, yz = 6U, xyz = 7U };

struct Strided {};

struct Collective {};

struct Pass {
    Kernel kernel;
    MTLSize grid{};
    MTLSize origin{};
    std::vector<id<MTLTexture> _Nullable> textures{};
    std::vector<Argument> arguments{};
    std::vector<id<MTLAllocation>> reached{};
    std::optional<MTLSize> group{};
    std::size_t scratch{};
    double weight{1.0};
    std::variant<Axes, Strided, Collective> partition{Axes::xyz};
    std::shared_ptr<Timing> timing{};

    auto timing_for(const Pipeline& pipeline) const -> const std::shared_ptr<Timing>& { return timing ? timing : pipeline.timing(); }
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
};

// --- [COMMAND_SUBMISSION]

struct Usage {
    double longest{};
    double seconds{};
    std::uint64_t peak{};
};

struct Timeline {
    std::chrono::steady_clock::time_point (*now)() noexcept {std::chrono::steady_clock::now};
    std::stop_token stop{};
};

class Machine {
public:
    static auto open(std::unique_ptr<Pipelines> pipelines) -> std::expected<std::unique_ptr<Machine>, Failure>;

    auto device() const -> id<MTLDevice> { return pipelines_->device(); }

    auto pipelines() -> Pipelines& { return *pipelines_; }

    auto usage() const -> Usage;

private:
    friend class Schedule;

    struct Command_slot;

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
    std::condition_variable_any available_{};
    std::chrono::steady_clock::time_point last_completion_{};
    std::chrono::steady_clock::time_point resume_after_{};
    std::shared_ptr<Timing> transfer_cost_{std::make_shared<Timing>()};
    bool submissions_revoked_{};
    Usage usage_{};
    mutable std::mutex state_mutex_{};
};

class Schedule {
public:
    Schedule(Machine& machine, id<MTL4CommandQueue> queue, scheduling_pace pace = scheduling_pace_shared, id _Nullable backing = nil, Timeline timeline = {});

    ~Schedule();

    Schedule(Schedule&&) = delete;

    auto run(const Pass& pass) -> std::expected<void, Failure>;
    auto run(std::span<const Pass> passes) -> std::expected<void, Failure>;
    auto run(const Command& command) -> std::expected<void, Failure>;
    auto run(const Framework& framework) -> std::expected<void, Failure>;
    auto copy(id<MTLTexture> from, id<MTLTexture> into) -> std::expected<void, Failure>;
    auto fill(Range range, std::uint8_t value = 0U) -> std::expected<void, Failure>;
    auto finish(std::expected<void, Failure> recorded = {}) -> std::expected<void, Failure>;

    auto finish(std::invocable auto work) -> std::expected<void, Failure> { return finish(contain(std::move(work))); }

private:
    struct Release {
        auto operator()(Machine* machine) const noexcept -> void;
    };

    struct Partition;

    auto encode_partition(Partition& partition, const Pass& pass, const Pipeline& pipeline, simd_ulong3 group, simd_ulong3 origin, simd_ulong3 extent) -> std::expected<void, Failure>;
    auto encode_with_budget(Partition& partition, const std::shared_ptr<Timing>& timing, double work, std::invocable auto encode, std::function<std::expected<void, Failure>()> split = {})
        -> std::expected<void, Failure>;
    auto encode_in_separate_buffer(std::invocable auto encode) -> std::expected<void, Failure>;
    auto record(std::invocable auto operation) -> std::expected<void, Failure>;
    auto abandon() -> void;

    auto claim() -> std::expected<void, Failure>;
    auto begin() -> std::expected<void, Failure>;
    auto submit(bool settled = false) -> std::expected<void, Failure>;
    auto release(std::size_t remaining) -> std::expected<void, Failure>;
    auto settle(std::size_t remaining) -> std::expected<void, Failure>;

    Machine& machine_;
    id<MTL4CommandQueue> queue_;
    std::unique_ptr<Machine, Release> turn_{};
    std::shared_ptr<std::expected<void, Failure>> completion_result_{std::make_shared<std::expected<void, Failure>>()};
    std::shared_ptr<Machine::Command_slot> frame_{};
    id _Nullable backing_;
    Timeline timeline_;
    scheduling_pace pace_{};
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

auto load(const Pipelines& pipelines, std::span<const Pass> passes, scheduling_pace pace) -> double;

auto encoded(Pipelines& pipelines, std::span<const Pass> passes, id<MTLComputeCommandEncoder> encoder, NSMutableSet<id<MTLAllocation>>* _Nullable retained = nil) -> std::expected<void, Failure>;

}

#pragma clang assume_nonnull end
