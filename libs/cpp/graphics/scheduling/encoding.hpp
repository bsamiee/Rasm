#pragma once

#include <Foundation/Foundation.h>
#include <IOSurface/IOSurfaceTypes.h>
#include <Metal/Metal.h>
#include <objc/objc.h>
#include <simd/simd.h>

#include <array>
#include <bit>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <map>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <variant>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/overloaded.hpp"
#include "outcome.hpp"
#include "pace.hpp"
#include "pipelines.hpp"
#include "queue.hpp"

#pragma clang assume_nonnull begin

namespace graphics::scheduling {

// --- [TYPES] ---------------------------------------------------------------------------

// --- [ACCESSES]

enum class Conflict : std::uint8_t { none, shared, aliased };

struct Storage {
    id<MTLAllocation> resource;
    id<MTLAllocation> allocation;
    id<MTLAllocation> root;
    NSRange placement{};
    NSRange mapped{};
    std::size_t step{};
    IOSurfaceID surface{};
    bool written{};
    bool ordered{};

    auto identity() const -> std::uintptr_t { return surface != 0U ? surface : std::bit_cast<std::uintptr_t>((__bridge const void*)allocation); }

    auto overlaps(const Storage& other) const -> bool {
        return root == other.root || (surface != 0U && surface == other.surface) || (allocation == other.allocation && NSIntersectionRange(placement, other.placement).length != 0U)
               || NSIntersectionRange(mapped, other.mapped).length != 0U;
    }

    auto conflict(const Storage& later) const -> Conflict {
        const bool dependent = step != later.step && (written || later.written) && overlaps(later);
        const auto found = root == later.root ? (ordered ? Conflict::none : Conflict::shared) : Conflict::aliased;
        return dependent ? found : Conflict::none;
    }
};

struct History {
    std::vector<Storage> touched{};

    auto follow(std::span<const Storage> accesses) -> Conflict;
};

// --- [MEMORY]

struct Residents {
    std::map<std::uintptr_t, std::uint64_t> sizes{};
    std::uint64_t bytes{};

    auto add(std::uintptr_t identity, std::uint64_t size) -> void { bytes += sizes.try_emplace(identity, size).second ? size : 0U; }

    auto add(const Storage& storage) -> void { add(storage.identity(), storage.allocation.allocatedSize); }

    auto with(std::span<const Storage> accesses) const -> std::uint64_t {
        Residents added{};
        std::ranges::for_each(accesses | std::views::filter([&](const Storage& storage) { return !sizes.contains(storage.identity()); }), [&](const Storage& storage) { added.add(storage); });
        return bytes + added.bytes;
    }
};

// --- [TIMING]

struct Workloads {
    struct Entry {
        double work{};
        double predicted{};
        double largest{};
        std::size_t dispatches{};
    };

    std::map<std::shared_ptr<Timing>, Entry> entries{};
    double predicted{};

    auto add(const std::shared_ptr<Timing>& timing, double work) -> void;
    auto learn(double elapsed, bool trial = false) const -> void;
};

// --- [COMMANDS]

struct Latest {
    id<MTL4CommandBuffer> _Nullable commands{};
    id<MTL4ComputeCommandEncoder> _Nullable encoder{};
    id<MTL4RenderCommandEncoder> _Nullable pass{};
    id<MTL4CounterHeap> _Nullable heap{};
};

struct Earlier {
    id<MTLCommandBuffer> _Nullable commands{};
    id<MTLCommandEncoder> _Nullable encoder{};
    id<MTLCounterSampleBuffer> _Nullable samples{};
    bool begun{};
};

struct Commands : std::variant<Latest, Earlier> {
    using variant::variant;
};

struct Command_slot {
    id<MTL4CommandAllocator> allocator;
    id<MTL4CommandBuffer> commands;
    id<MTLResidencySet> resident;
    std::array<id<MTL4ArgumentTable>, scheduling_stage_object + 1U> tables;
    id<MTLBuffer> constants;
    std::size_t constant_offset{};
    Commands into{};
    id<MTLFence> _Nullable fence{};
    std::optional<NSUInteger> span{};
    History history{};
    NSMutableSet<id<MTLAllocation>>* resources{[NSMutableSet new]};
    std::vector<std::function<void()>> encodings{};
    std::vector<Pipeline> drawn{};
    Residents own{};
    Residents in_flight{};
    Workloads workloads{};

    static auto open(id<MTLDevice> device) -> std::expected<std::unique_ptr<Command_slot>, Failure>;

    auto begin(Commands given) -> std::expected<void, Failure>;
    auto end(bool holds) -> void;
    auto retire() -> void;
    auto clear() -> void;

    auto retain(id<MTLAllocation> allocation) const -> void;
    auto order(std::span<const Storage> accesses) -> void;
};

// --- [WORK]

struct Work {
    simd_ulong3 extent{1U, 1U, 1U};
    simd_ulong3 grain{extent};
    simd_ulong3 finest{grain};
    simd_ulong3 least{grain};
    std::function<double(simd_ulong3)> amount{[](simd_ulong3) static { return 0.0; }};
    std::function<std::expected<void, Failure>(Command_slot&, std::span<const Storage>, simd_ulong3, simd_ulong3)> encode{};
    std::function<void(id<MTL4CommandQueue>)> enqueue{};
    std::vector<Access> touched{};
    std::shared_ptr<Timing> timing{};
    bool tried{};

    auto priced() const -> double;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto storages(std::span<const Access> accesses, std::size_t step = 0U) -> std::vector<Storage>;

auto kernels_of(std::span<const Pass> passes) -> std::vector<Kernel>;

auto kernels_of(std::span<const Step> steps) -> std::vector<Kernel>;

auto work_of(const Pipelines& pipelines, const std::shared_ptr<Timing>& transfers, const Pass& pass) -> std::expected<Work, Failure>;

auto work_of(const Pipelines& pipelines, const std::shared_ptr<Timing>& transfers, const Step& step) -> std::expected<Work, Failure>;

auto time_of(std::span<const Work> works) -> Demand;

auto demand(std::span<const Work> works) -> Demand;

auto lent(id<NSObject> commands, std::span<const Step> steps) -> std::expected<Commands, Failure>;

auto fitted(std::span<const Step> steps, const scheduling_attachments& pass, bool earlier) -> std::vector<Step>;

}

#pragma clang assume_nonnull end
