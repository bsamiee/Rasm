#pragma once

#include <array>
#include <chrono>
#include <cstddef>
#include <span>
#include <stop_token>
#include <variant>

#include "graphics/scheduling/pace.h"
#include "graphics/scheduling/pipelines.hpp"

#pragma clang assume_nonnull begin

namespace graphics::scheduling {

// --- [TYPES] ---------------------------------------------------------------------------

struct Range {
    id<MTLBuffer> buffer;
    std::size_t offset{};
    std::size_t stride{};
};

struct Argument {
    std::size_t slot;
    std::variant<Range, std::vector<std::byte>, id<MTLAccelerationStructure>> value;
};

struct Pass {
    Kernel kernel;
    MTLSize grid{};
    MTLSize origin{};
    std::vector<id<MTLTexture> _Nullable> textures{};
    std::vector<Argument> arguments{};
    std::vector<id<MTLAllocation>> reached{};
    std::optional<MTLSize> group{};
    std::optional<Range> groups{};
    std::size_t scratch{};
    double weight{1.0};
    bool whole{};
};

struct Access {
    id<MTLAllocation> resource;
    bool written;
};

struct Command {
    std::vector<Access> touched;
    std::function<void(id<MTL4ComputeCommandEncoder>)> encode;
};

struct Framework {
    std::vector<Access> touched;
    std::function<void(id<MTL4CommandBuffer>)> encode;
};

struct Usage {
    double longest{};
    double seconds{};
    std::uint64_t peak{};
};

class Machine {
public:
    static auto open(std::unique_ptr<Pipelines> pipelines) -> Outcome<std::unique_ptr<Machine>>;

    auto device() const -> id<MTLDevice> { return pipelines_->device(); }

    auto pipelines() -> Pipelines& { return *pipelines_; }

    auto usage() const -> Usage;
    auto take_usage() -> Usage;

private:
    friend class Schedule;

    struct Frame;

    static constexpr auto frames = 3UZ;

    Machine(std::unique_ptr<Pipelines> pipelines, id<MTL4ArgumentTable> table, std::array<std::shared_ptr<Frame>, frames> ring)
        : pipelines_{std::move(pipelines)}, table_{table}, ring_{std::move(ring)} {}

    std::unique_ptr<Pipelines> pipelines_;
    id<MTL4ArgumentTable> table_;
    std::array<std::shared_ptr<Frame>, frames> ring_;
    std::bitset<buffer_slots> bound_buffers_{};
    std::size_t bound_textures_{};
    std::size_t begun_{};
    std::size_t landed_{};
    std::chrono::steady_clock::time_point rested_{};
    Cost moving_{};
    Usage usage_{};
    bool endless_{};
    std::timed_mutex turn_{};
    std::timed_mutex recording_{};
    mutable std::mutex counting_{};
};

class Schedule {
public:
    Schedule(Machine& machine, id<MTL4CommandQueue> queue, scheduling_pace pace = scheduling_pace_shared, std::stop_token stop = {});

    ~Schedule();

    Schedule(Schedule&&) = delete;

    auto run(const Pass& pass) -> Outcome<>;
    auto run(std::span<const Pass> passes) -> Outcome<>;
    auto run(const Command& command) -> Outcome<>;
    auto run(const Framework& framework) -> Outcome<>;
    auto copy(id<MTLTexture> from, id<MTLTexture> into) -> Outcome<>;
    auto fill(Range range, std::uint8_t value = 0U) -> Outcome<>;
    auto map(id<MTLTexture> sparse, id<MTLHeap> _Nullable heap, std::span<const MTL4UpdateSparseTextureMappingOperation> tiles) -> Outcome<>;
    auto finish() -> Outcome<>;

private:
    struct Region {
        std::array<std::size_t, 3> origin;
        std::array<std::size_t, 3> extent;
    };

    struct Memory {
        id<MTLAllocation> owner;
        id<MTLAllocation> resource;
        std::size_t begin;
        std::size_t end;
        bool written;
    };

    static auto memory(const Access& access) -> Memory;

    auto divided(const Pass& pass, Pipeline& pipeline, MTLSize group, const Region& region) -> Outcome<>;
    auto placed(Cost& cost, double work, std::invocable auto encode) -> Outcome<>;
    auto alone(const auto& work, std::invocable auto encode) -> Outcome<>;
    auto moved(std::size_t bytes, const Command& command) -> Outcome<>;

    auto encode(const Pass& pass, const Pipeline& pipeline, MTLSize group, const Region& region) -> Outcome<>;
    auto bind(const Pass& pass, const Pipeline& pipeline) -> Outcome<>;
    auto order(std::span<const Access> touched) -> void;
    auto store(std::span<const std::byte> held) -> Outcome<MTLGPUAddress>;

    auto claim() -> Outcome<>;
    auto rest() -> Outcome<>;
    auto begin() -> Outcome<>;
    auto enter() -> Outcome<>;
    auto leave() -> void;
    auto submit(bool settled = false) -> Outcome<>;
    auto release(std::size_t remaining) -> Outcome<>;
    auto settle(std::size_t remaining) -> Outcome<>;
    auto land(Machine::Frame& frame) -> void;

    Machine& machine_;
    std::unique_lock<std::timed_mutex> recording_;
    id<MTL4CommandQueue> queue_;
    scheduling_pace pace_;
    std::stop_token stop_;
    std::shared_ptr<Outcome<>> fate_{std::make_shared<Outcome<>>()};
    std::shared_ptr<Machine::Frame> frame_{};
    id<MTL4ComputeCommandEncoder> _Nullable encoder_{};
    std::vector<Memory> touched_{};
    const Pass* _Nullable bound_{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Value>
    requires std::is_trivially_copyable_v<Value>
auto bytes(const Value& value) -> std::vector<std::byte> {
    const auto stored = std::as_bytes(std::span{&value, 1UZ});
    return {stored.begin(), stored.end()};
}

auto encode(const Pass& pass, Pipelines& pipelines, id<MTLComputeCommandEncoder> encoder) -> Outcome<>;

}

#pragma clang assume_nonnull end
