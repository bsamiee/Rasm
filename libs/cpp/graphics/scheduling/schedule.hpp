#pragma once

#include <simd/simd.h>

#include <array>
#include <chrono>
#include <cstddef>
#include <span>
#include <variant>

#include "graphics/scheduling/pace.h"
#include "graphics/scheduling/pipelines.hpp"
#include "graphics/scheduling/outcome.hpp"
#include <Metal/MTLTypes.h>
#include <concepts>
#include <cstdint>
#include <dispatch/dispatch.h>
#include <functional>
#include <memory>
#include <mutex>
#include <objc/objc.h>
#include <optional>
#include <ranges>
#include <simd/vector_types.h>
#include <utility>
#include <vector>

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
    std::size_t scratch{};
    double weight{1.0};
    bool whole{};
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

private:
    friend class Schedule;

    struct Frame;

    static constexpr auto overlapping = 1UZ;

    explicit Machine(std::unique_ptr<Pipelines> pipelines)
        : pipelines_{std::move(pipelines)} {}

    std::unique_ptr<Pipelines> pipelines_;
    std::array<std::shared_ptr<Frame>, overlapping + 1U> frames_{};
    std::size_t begun_{};
    std::size_t landed_{};
    dispatch_semaphore_t turn_{dispatch_semaphore_create(1)};
    std::chrono::steady_clock::time_point rested_{};
    Cost moving_{};
    bool endless_{};
    bool refused_{};
    Usage usage_{};
    mutable std::mutex counting_{};
};

class Schedule {
public:
    Schedule(Machine& machine, id<MTL4CommandQueue> queue, scheduling_pace pace = scheduling_pace_shared);

    ~Schedule();

    Schedule(Schedule&&) = delete;

    auto run(const Pass& pass) -> Outcome<>;
    auto run(std::span<const Pass> passes) -> Outcome<>;
    auto run(const Command& command) -> Outcome<>;
    auto run(const Framework& framework) -> Outcome<>;
    auto copy(id<MTLTexture> from, id<MTLTexture> into) -> Outcome<>;
    auto fill(Range range, std::uint8_t value = 0U) -> Outcome<>;
    auto finish() -> Outcome<>;

private:
    auto divided(const Pass& pass, Pipeline& pipeline, simd_ulong3 group, simd_ulong3 origin, simd_ulong3 extent) -> Outcome<>;
    auto placed(Cost& cost, double work, double unmeasured, auto refused, std::invocable auto encode) -> Outcome<>;
    auto alone(std::invocable auto encode) -> Outcome<>;

    auto claim() -> Outcome<>;
    auto begin() -> Outcome<>;
    auto submit(bool settled = false) -> Outcome<>;
    auto release(std::size_t remaining) -> Outcome<>;
    auto settle(std::size_t remaining) -> Outcome<>;

    Machine& machine_;
    id<MTL4CommandQueue> queue_;
    scheduling_pace pace_{};
    std::shared_ptr<Outcome<>> fate_{std::make_shared<Outcome<>>()};
    std::shared_ptr<Machine::Frame> frame_{};
    bool claimed_{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Value>
    requires std::is_trivially_copyable_v<Value>
auto bytes(const Value& value) -> std::vector<std::byte> {
    return std::as_bytes(std::span{&value, 1UZ}) | std::ranges::to<std::vector>();
}

}

#pragma clang assume_nonnull end
