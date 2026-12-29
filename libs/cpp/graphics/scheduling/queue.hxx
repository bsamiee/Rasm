#pragma once

#include <Foundation/Foundation.h>
#include <Metal/Metal.h>
#include <objc/objc.h>
#include <simd/simd.h>

#include <algorithm>
#include <array>
#include <chrono>
#include <compare>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <filesystem>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <tuple>
#include <type_traits>
#include <utility>
#include <variant>
#include <vector>

#include "data/outcomes/overloaded.hxx"
#include "errors.hxx"
#include "pace.h"
#include "plan.h"
#include "queue.h"
#include "transients.hxx"

#pragma clang assume_nonnull begin

namespace graphics::scheduling {

// --- [TYPES] ---------------------------------------------------------------------------

// --- [KERNELS]

struct Constant {
    std::uint32_t index{};
    std::uint32_t value{};
    scheduling_constant_type type{scheduling_constant_type_uint};

    auto operator<=>(const Constant&) const = default;
};

struct Function {
    std::string name;
    std::vector<Constant> constants{};

    auto operator<=>(const Function&) const = default;
};

struct Chain {
    std::string name;
    std::vector<Function> steps;
    std::string advance{};
    std::uint32_t inputs{2U};

    auto operator<=>(const Chain&) const = default;
};

struct Color_target {
    MTLPixelFormat format{};
    scheduling_blend blend{};
    bool written{true};

    auto operator<=>(const Color_target&) const = default;
};

struct Raster {
    std::string vertex;
    std::string object{};
    std::vector<Color_target> targets{};
    scheduling_primitive primitive{scheduling_primitive_triangle};
    scheduling_comparison comparison{scheduling_comparison_always};
    bool deepens{};
    std::size_t samples{1U};
    std::optional<std::array<MTLPixelFormat, 2>> earlier{};

    auto operator<=>(const Raster&) const = default;
};

struct Kernel {
    std::string name;
    std::vector<Constant> constants{};
    std::vector<std::string> reachable{};
    std::vector<Function> direct{};
    std::optional<Chain> chain{};
    id<MTLLibrary> _Nullable library{};
    std::optional<std::uint32_t> omitted{};
    std::vector<Constant> general{};
    std::optional<Raster> raster{};

    auto compare(const Kernel& other) const {
        const auto key = [](const Kernel& kernel) static { return std::tie(kernel.name, kernel.constants, kernel.reachable, kernel.direct, kernel.chain, kernel.raster); };
        return key(*this) <=> key(other);
    }

    auto operator<(const Kernel& other) const -> bool;
};

// --- [PASSES]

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
    std::vector<Group_memory> memory{};
    double weight{1.0};
    scheduling_unit unit{scheduling_unit_threads};
    scheduling_axis_flags cut{scheduling_axis_flags_all};
    std::optional<Range> counted{};
    std::uint64_t workload{};
};

struct Target {
    id<MTLTexture> _Nullable texture;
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
    Pass pass;
    std::array<Stage_arguments, scheduling_stage_object> stages{};
};

struct Drawing {
    std::vector<Target> colors{};
    std::optional<Target> depth{};
    MTLSize size{};
    std::vector<Draw> draws{};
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
    std::size_t bytes{};
    std::function<void(id<MTL4ComputeCommandEncoder>)> encode;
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

    static auto open(const Memory& memory, const Shape& shape, std::span<const scheduling_region> boxes) -> std::expected<Mapping, Failure>;
    static auto pages_of(id<MTLAllocation> allocation) -> id<MTLHeap> _Nullable;
};

struct Step : std::variant<Pass, Fill, Copy, Command, Framework, Mapping, Drawing> {
    using variant::variant;

    auto drawing() -> std::optional<Drawing&> {
        return visit<std::optional<Drawing&>>(data::outcomes::Overloaded{[](Drawing& held) static { return std::optional<Drawing&>{held}; }, [](auto&) static { return std::optional<Drawing&>{}; }});
    }
};

// --- [PLANS]

struct Bound {
    id<MTLResource> _Nullable resource{};
    std::size_t offset{};
    std::uint64_t version{};
    std::uint32_t passed{};
    scheduling_format format{};
};

class Stream {
public:
    struct Pair {
        id<MTLResource> held;
        std::uint64_t bytes;
        std::uint64_t identity;
        std::uint32_t number;
        std::uint32_t role;
        id<MTLResource> _Nullable spare{};
    };

    auto pairs() const [[clang::lifetimebound]] -> std::span<const Pair> { return pairs_; }

    auto resource(std::uint32_t role) const -> id<MTLResource> _Nullable {
        const auto found = std::ranges::find(pairs_, role, &Pair::role);
        return found != pairs_.end() ? found->held : nil;
    }

    auto resume(std::vector<Pair> pairs) -> void { pairs_ = std::move(pairs); }

    auto clear() -> void { pairs_.clear(); }

private:
    friend class Queue;

    std::vector<Pair> pairs_{};
};

struct Operation {
    scheduling_planner _Nullable planner{};
    const void* record;
    scheduling_request request{};
    id<MTLLibrary> _Nullable library{};
    std::span<Bound> resources{};
    std::vector<id<MTLAllocation>> reached{};
    Stream* _Nullable stream{};
    std::function<std::expected<id<MTLResource>, Failure>(const scheduling_resource&, const Shape&)> allocate{};
};

struct Recording {
    std::vector<Step> steps;
    std::shared_ptr<const void> retained;
};

// --- [DEMANDS]

struct Demand {
    double seconds{};
    double indivisible{};
    std::size_t unmeasured{};
    bool constrained{};
    std::uint64_t together{};
    std::uint64_t largest{};

    auto fits(scheduling_pace pace) const -> bool;
};

struct Portion {
    double first{0.0};
    double last{1.0};
};

// --- [SUBMISSION]

struct Opening {
    std::span<const scheduling_shaders> shaders{};
    std::span<const id<MTLLibrary>> libraries{};
    std::span<const std::filesystem::path> library_paths{};
    std::filesystem::path archives{};
    std::filesystem::path shipped{};
    std::filesystem::path script{};
    std::optional<std::uint64_t> layout{};
    std::optional<std::uint64_t> kept{};
    scheduling_memory memory{};

    auto limit(id<MTLDevice> device) const -> std::uint64_t {
        constexpr auto kept_share = 8U;
        const auto shared = [&] {
            const std::uint64_t recommended = device.recommendedMaxWorkingSetSize;
            return std::min(memory.room != nullptr ? memory.room(memory.context, 0U) : recommended, recommended) / kept_share;
        };
        return kept ? *kept : shared();
    }

    static auto of(std::optional<const scheduling_opening&> stated, std::span<const scheduling_shaders> shaders, std::optional<std::uint64_t> layout = {}) -> Opening {
        const auto given = stated.value_or(scheduling_opening{});
        return {
            .shaders = shaders,
            .archives = given.archives != nullptr ? given.archives : "",
            .shipped = given.shipped != nullptr ? given.shipped : "",
            .script = given.script != nullptr ? given.script : "",
            .layout = layout,
            .kept = given.kept != 0U ? std::optional{given.kept} : std::nullopt,
            .memory = given.memory
        };
    }
};

struct Submission {
    scheduling_pace pace{};
    id<NSObject> _Nullable retained{};
    const std::uint32_t* _Nullable cancelled{};
    double* _Nullable share{};
    std::uint64_t memory{};
};

class Schedule {
public:
    Schedule() = default;
    Schedule(Schedule&&) = delete;
    virtual ~Schedule();

    virtual auto wait() -> std::expected<void, Failure> = 0;

    auto run(std::span<const Pass> passes, Portion portion = {}) -> std::expected<void, Failure> { return perform(passes, portion); }

    auto run(std::span<const Step> steps, Portion portion = {}) -> std::expected<void, Failure> { return perform(steps, portion); }

    auto run(const Step& step, Portion portion = {}) -> std::expected<void, Failure> { return run(std::span{&step, 1UZ}, portion); }

    auto copy(id<MTLTexture> from, id<MTLTexture> into) -> std::expected<void, Failure> { return run(Copy{.from = from, .into = into}); }

    auto fill(Range range, std::uint8_t value = 0U) -> std::expected<void, Failure> { return run(Fill{.range = range, .value = value}); }

protected:
    virtual auto perform(std::span<const Pass> passes, Portion portion) -> std::expected<void, Failure> = 0;
    virtual auto perform(std::span<const Step> steps, Portion portion) -> std::expected<void, Failure> = 0;
};

struct Lent {
    std::expected<void, Failure> outcome{};
    id<NSObject> _Nullable retained{};
};

struct Built {
    std::optional<std::chrono::duration<double>> took{};
    std::size_t group_threads{};
    std::size_t group_bytes{};
    std::size_t sample_bytes{};
};

class Queue {
public:
    struct State;

    Queue(std::shared_ptr<State> state, std::uint64_t kept);

    static auto open(id<MTL4CommandQueue> queue, const Opening& opening) -> std::expected<std::shared_ptr<Queue>, Failure>;

    auto device() const -> id<MTLDevice>;

    auto memory() const -> Memory;

    auto usage() const -> scheduling_usage;

    auto library(const std::string& function) const -> id<MTLLibrary> _Nullable;

    // --- [PIPELINES]

    auto begin(std::span<const Kernel> kernels) const -> void;

    auto built(const Kernel& kernel) const -> std::optional<Built>;

    auto prepare(std::span<const Kernel> kernels, std::optional<const std::uint32_t&> cancelled = {}) const -> std::expected<void, Failure>;

    auto pipeline(const Kernel& kernel) const -> std::expected<id<MTLComputePipelineState>, Failure>;

    // --- [STEPS]

    auto demand(std::span<const Step> steps) const -> std::expected<Demand, Failure>;

    auto prepare(std::span<const Step> steps, const Submission& submission = {}) const -> std::expected<Demand, Failure>;

    template <std::invocable<Schedule&> Record, typename Result = std::invoke_result_t<Record, Schedule&>>
    auto submit(Record record, const Submission& submission = {}) const -> Result {
        std::optional<Result> recorded{};
        const auto kept = [&](Schedule& schedule) -> std::expected<void, Failure> {
            const auto& result = recorded.emplace(std::invoke(record, schedule));
            return result.has_value() ? std::expected<void, Failure>{} : std::unexpected{result.error()};
        };
        return perform(kept, submission).and_then([&] { return *std::move(recorded); });
    }

    auto encode(std::span<const Step> steps, scheduling_commands& commands, std::shared_ptr<const void> backing = {}) const -> Lent;

    // --- [PLANS]

    auto steps(std::span<const Operation> operations) const -> std::expected<Recording, Failure>;

    auto prepare(std::span<const Operation> operations) const -> std::expected<double, Failure>;

    auto run(std::span<const Operation> operations, const Submission& submission = {}) const -> std::expected<void, Failure>;

    auto encode(std::span<const Operation> operations, scheduling_commands& commands) const -> Lent;

private:
    class Cache;
    class Lowering;

    auto perform(const std::function<std::expected<void, Failure>(Schedule&)>& record, const Submission& submission) const -> std::expected<void, Failure>;
    auto lowered(std::span<const Operation> operations, bool ahead, bool lent = false) const -> std::expected<std::shared_ptr<Lowering>, Failure>;
    auto recorded(std::span<const Operation> operations, bool marked, bool lent = false, std::optional<const Submission&> running = {}) const -> std::expected<Recording, Failure>;
    static auto followed(std::span<const Operation> operations, std::expected<void, Failure> outcome) -> std::expected<void, Failure>;

    std::shared_ptr<State> state_;
    std::shared_ptr<Cache> cache_;
};

}

struct graphics_session {
    std::shared_ptr<graphics::scheduling::Queue> queue;
};

namespace graphics::scheduling {

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Value>
    requires std::is_trivially_copyable_v<Value>
auto bytes(const Value& value) -> std::vector<std::byte> {
    return std::as_bytes(std::span{&value, 1UZ}) | std::ranges::to<std::vector>();
}

auto library_of(id<MTLDevice> device, const scheduling_shaders& shaders) -> std::expected<id<MTLLibrary>, Failure>;

auto refused(const scheduling_refusal& refusal) -> std::unexpected<Failure>;

}

#pragma clang assume_nonnull end
