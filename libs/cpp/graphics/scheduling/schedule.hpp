#pragma once

#include <Metal/MTLTypes.h>
#include <dispatch/dispatch.h>
#include <objc/objc.h>
#include <simd/simd.h>
#include <simd/vector_types.h>

#include <array>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <memory>
#include <mutex>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <variant>
#include <vector>

#include "graphics/scheduling/outcome.hpp"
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
    static auto open(std::unique_ptr<Pipelines> pipelines) -> std::expected<std::unique_ptr<Machine>, Failure>;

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
    dispatch_group_t resting_{dispatch_group_create()};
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

    auto run(const Pass& pass) -> std::expected<void, Failure>;
    auto run(std::span<const Pass> passes) -> std::expected<void, Failure>;
    auto run(const Command& command) -> std::expected<void, Failure>;
    auto run(const Framework& framework) -> std::expected<void, Failure>;
    auto copy(id<MTLTexture> from, id<MTLTexture> into) -> std::expected<void, Failure>;
    auto fill(Range range, std::uint8_t value = 0U) -> std::expected<void, Failure>;
    auto finish() -> std::expected<void, Failure>;

private:
    auto divided(const Pass& pass, Pipeline& pipeline, simd_ulong3 group, simd_ulong3 origin, simd_ulong3 extent) -> std::expected<void, Failure>;
    auto placed(Cost& cost, double work, std::invocable auto encode) -> std::expected<void, Failure>;
    auto alone(std::invocable auto encode) -> std::expected<void, Failure>;

    auto claim() -> std::expected<void, Failure>;
    auto begin() -> std::expected<void, Failure>;
    auto submit(bool settled = false) -> std::expected<void, Failure>;
    auto release(std::size_t remaining) -> std::expected<void, Failure>;
    auto settle(std::size_t remaining) -> std::expected<void, Failure>;

    Machine& machine_;
    id<MTL4CommandQueue> queue_;
    std::shared_ptr<std::expected<void, Failure>> fate_{std::make_shared<std::expected<void, Failure>>()};
    std::shared_ptr<Machine::Frame> frame_{};
    scheduling_pace pace_{};
    bool claimed_{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Value>
    requires std::is_trivially_copyable_v<Value>
auto bytes(const Value& value) -> std::vector<std::byte> {
    return std::as_bytes(std::span{&value, 1UZ}) | std::ranges::to<std::vector>();
}

auto load(Pipelines& pipelines, std::span<const Pass> passes, scheduling_pace pace) -> double;

auto encoded(Pipelines& pipelines, std::span<const Pass> passes, id<MTLComputeCommandEncoder> encoder) -> std::expected<void, Failure>;

}

#pragma clang assume_nonnull end
