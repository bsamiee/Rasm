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
#include <set>
#include <span>
#include <string_view>
#include <thread>
#include <utility>
#include <variant>
#include <vector>

#include "clock.hpp"
#include "outcome.hpp"
#include "pace.h"
#include "pipelines.hpp"
#include "plan.h"

#pragma clang assume_nonnull begin

namespace graphics::scheduling {

// --- [TYPES] ---------------------------------------------------------------------------

// --- [PASS_DESCRIPTORS]

struct Range {
    id<MTLBuffer> buffer;
    std::size_t offset{};
    std::size_t stride{};
    std::size_t length{};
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
};

struct Target {
    id<MTLTexture> texture;
    std::size_t level{};
    std::size_t plane{};
    bool cleared{};
    simd_float4 clear{};
};

struct Stage_arguments {
    std::vector<id<MTLTexture> _Nullable> textures{};
    std::vector<Argument> arguments{};
};

struct Draw {
    Kernel kernel;
    MTLSize grid{};
    MTLSize origin{};
    std::array<Stage_arguments, scheduling_stage_object + 1U> stages{};
    std::vector<id<MTLAllocation>> reached{};
    std::vector<id<MTLAllocation>> written{};
    std::optional<MTLSize> group{};
    std::vector<Group_memory> memory{};
    double weight{1.0};
    std::optional<Range> counted{};
};

struct Drawing {
    std::vector<Target> colors{};
    std::optional<Target> depth{};
    std::vector<Draw> draws{};

    auto continues(const Drawing& later) const -> bool;
};

struct Access {
    id<MTLAllocation> resource;
    bool written{};
};

struct Fill {
    Range range;
    std::uint8_t value{};
};

struct Copy {
    std::variant<id<MTLTexture>, Range> from;
    std::variant<id<MTLTexture>, Range> into;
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

struct Step : std::variant<Pass, Fill, Copy, Command, Framework, Mapping, Drawing> {
    using variant::variant;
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

struct Transfer;

struct Portion {
    double first{0.0};
    double last{1.0};
};

struct Timeline {
    const std::uint32_t* _Nullable cancelled{};
    double* _Nullable share{};
    std::chrono::steady_clock::time_point (*now)() noexcept {std::chrono::steady_clock::now};
};

class Machine {
public:
    static auto open(std::unique_ptr<Pipelines> pipelines) -> std::expected<std::unique_ptr<Machine>, Failure>;

    auto device() const -> id<MTLDevice> { return pipelines_->device(); }

    auto pipelines() -> Pipelines& { return *pipelines_; }

    auto usage() const -> scheduling_usage;

private:
    friend class Queue;
    friend class Schedule;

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

class Schedule {
public:
    Schedule(Machine& machine,
        id<MTL4CommandQueue> queue,
        scheduling_pace pace = scheduling_pace_shared,
        id<NSObject> _Nullable backing = nil,
        Timeline timeline = {},
        std::optional<std::uint64_t> memory = {});

    ~Schedule();

    Schedule(Schedule&&) = delete;

    auto run(const Step& step, Portion portion = {}) -> std::expected<void, Failure> { return run(std::span{&step, 1UZ}, portion); }

    auto run(std::span<const Pass> passes, Portion portion = {}) -> std::expected<void, Failure>;
    auto run(std::span<const Step> steps, Portion portion = {}) -> std::expected<void, Failure>;

    auto copy(id<MTLTexture> from, id<MTLTexture> into) -> std::expected<void, Failure> { return run(Copy{.from = from, .into = into}); }

    auto fill(Range range, std::uint8_t value = 0U) -> std::expected<void, Failure> { return run(Fill{.range = range, .value = value}); }

    auto wait() -> std::expected<void, Failure>;
    auto finish(std::expected<void, Failure> recorded = {}) -> std::expected<void, Failure>;

    auto finish(std::invocable auto work) -> std::expected<void, Failure> { return finish(contain(std::move(work))); }

private:
    struct Release {
        auto operator()(Machine* machine) const noexcept -> void;
    };

    friend class Queue;

    struct Charge;

    auto attempt(std::span<const Step> steps) -> std::expected<void, Failure>;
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
    Clock clock_;
    std::unique_ptr<Machine, Release> turn_{};
    std::shared_ptr<std::expected<void, Failure>> completion_result_{std::make_shared<std::expected<void, Failure>>()};
    std::shared_ptr<Command_slot> frame_{};
    id<NSObject> _Nullable backing_;
    Timeline timeline_;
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

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Value>
    requires std::is_trivially_copyable_v<Value>
auto bytes(const Value& value) -> std::vector<std::byte> {
    return std::as_bytes(std::span{&value, 1UZ}) | std::ranges::to<std::vector>();
}

#ifdef __OBJC__
template <std::convertible_to<id> Encoder, std::invocable<Encoder> Operation>
auto with_encoder(Encoder _Nullable encoder, std::string_view subject, Operation encode) -> std::expected<void, Failure> {
    @try {
        return encoder != nil ? std::invoke(std::move(encode), encoder) : failure(nil, subject);
    } @finally {
        [encoder endEncoding];
    }
}
#endif

auto aliases(id<MTLAllocation> _Nullable first, id<MTLAllocation> _Nullable second) -> bool;

auto demand(Pipelines& pipelines, std::span<const Pass> passes) -> std::expected<Demand, Failure>;

auto load(Pipelines& pipelines, std::span<const Pass> passes, scheduling_pace pace) -> double;

auto encoded(Pipelines& pipelines, std::span<const Pass> passes, id<MTLComputeCommandEncoder> encoder, NSMutableSet<id<MTLAllocation>>* _Nullable retained = nil) -> std::expected<void, Failure>;

auto encoded(Pipelines& pipelines, std::span<const Pass> passes, id<MTL4ComputeCommandEncoder> encoder) -> std::expected<std::shared_ptr<const void>, Failure>;

}

#pragma clang assume_nonnull end
