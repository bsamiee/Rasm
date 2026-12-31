#pragma once

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <objc/objc.h>
#include <simd/simd.h>

#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <map>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <string_view>
#include <variant>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/overloaded.hxx"
#include "errors.hxx"
#include "pace.hxx"
#include "pipelines.hxx"
#include "queue.hxx"
#include "transients.hxx"

#pragma clang assume_nonnull begin

namespace graphics::scheduling {

// --- [TYPES] ---------------------------------------------------------------------------

// --- [ACCESSES]

struct Storage : Placement {
    id<MTLAllocation> resource;
    id<MTLHeap> _Nullable pages{Mapping::pages_of(root)};
    std::size_t step{};
    bool written{};
    bool ordered{};

    Storage(id<MTLAllocation> held, bool writes)
        : Placement{Placement::of(held)}, resource{held}, written{writes} {}

    explicit(false) Storage(const Access& access)
        : Storage{access.resource, access.written} {}
};

struct History {
    std::vector<Storage> touched{};

    auto follow(std::span<const Storage> accesses) -> std::optional<MTL4VisibilityOptions>;
};

// --- [MEMORY]

struct Residents {
    std::map<std::uintptr_t, std::uint64_t> sizes{};
    std::uint64_t bytes{};

    auto add(std::uintptr_t identity, std::uint64_t size) -> void { bytes += sizes.try_emplace(identity, size).second ? size : 0U; }

    auto add(const Storage& storage) -> void { add(storage.identity(), storage.pages != nil ? storage.pages.allocatedSize : storage.allocation.allocatedSize); }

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

    auto buffer() const -> id<MTL4CommandBuffer> _Nullable { return commands != nil ? commands : pass != nil ? pass.commandBuffer : encoder.commandBuffer; }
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

struct Lending {
    Protocol* kind;
    bool (*takes)(const Step&){};
    Commands (*enter)(id<NSObject>){};

    auto open(id<NSObject> commands, id<MTLDevice> device) const -> std::expected<Commands, Failure>;
};

struct Command_slot {
    Memory memory;
    id<MTL4CommandAllocator> allocator;
    id<MTLResidencySet> resident;
    std::array<id<MTL4ArgumentTable>, scheduling_stage_object + 1U> tables;
    id<MTL4CommandBuffer> _Nullable commands{};
    id<MTLBuffer> _Nullable constants{};
    std::size_t constant_offset{};
    Commands into{};
    id<MTLFence> _Nullable fence{};
    std::optional<NSUInteger> span{};
    bool completed{};
    History history{};
    NSMutableSet<id<NSObject>>* resources{[NSMutableSet new]};
    std::vector<std::function<void()>> encodings{};
    std::vector<std::shared_ptr<const void>> plans{};
    Residents own{};
    Residents in_flight{};
    Workloads workloads{};
    std::unique_ptr<Command_slot> next{};

    static auto open(const Memory& memory) -> std::expected<std::unique_ptr<Command_slot>, Failure>;

    auto begin(Commands given) -> std::expected<void, Failure>;
    auto end(bool holds) -> void;
    auto retire() -> void;
    auto clear() -> void;

    auto retain(id<MTLAllocation> allocation) const -> void;
    auto order(std::span<const Storage> accesses) -> void;
};

// --- [WORK]

struct Halves {
    simd_ulong3 near;
    simd_ulong3 far;
    simd_ulong3 step;
};

struct Work {
    simd_ulong3 extent{1U, 1U, 1U};
    simd_ulong3 grain{extent};
    simd_ulong3 finest{grain};
    simd_ulong3 least{grain};
    std::function<double(simd_ulong3)> amount{[](simd_ulong3) static { return 0.0; }};
    std::function<std::expected<void, Failure>(Command_slot&, std::span<const Storage>, simd_ulong3, simd_ulong3)> encode{};
    std::function<void(id<MTL4CommandQueue>)> enqueue{};
    std::vector<Storage> accesses{};
    std::optional<const std::shared_ptr<const void>&> plan{};
    std::shared_ptr<Timing> timing{};
    std::string_view kernel{};
    bool tried{};
    bool constrained{};

    auto cost() const -> scheduling_cost;
    auto needs_trial(const scheduling_cost& price, bool preparing = true) const -> bool;
    auto admitted(double timeout, bool recording) const -> std::expected<void, Failure>;
    auto record(Command_slot& slot, simd_ulong3 first, simd_ulong3 part) const -> std::expected<void, Failure>;

    auto priced() const -> double;
    auto halves(simd_ulong3 part, bool measured) const -> std::optional<Halves>;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto kernels_of(std::span<const Pass> passes) -> std::vector<Kernel>;

auto kernels_of(std::span<const Step> steps) -> std::vector<Kernel>;

auto work_of(const Pipelines& pipelines, const std::shared_ptr<Timing>& transfers, const Pass& pass) -> std::expected<Work, Failure>;

auto work_of(const Pipelines& pipelines, const std::shared_ptr<Timing>& transfers, const Step& step) -> std::expected<Work, Failure>;

auto time_of(std::span<const Work> works, bool preparing = false) -> Demand;

auto demand(std::span<const Work> works) -> Demand;

auto lent(id<NSObject> commands, std::span<const Step> steps) -> std::expected<Lending, Failure>;

auto fitted(std::span<const Step> steps, const scheduling_attachments& pass, bool earlier) -> std::vector<Step>;

}

#pragma clang assume_nonnull end
