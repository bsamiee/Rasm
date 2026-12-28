#pragma once

#include <Foundation/Foundation.h>
#include <IOSurface/IOSurfaceTypes.h>
#include <Metal/Metal.h>
#include <dispatch/dispatch.h>
#include <objc/objc.h>
#include <simd/simd.h>

#include <algorithm>
#include <array>
#include <bit>
#include <chrono>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <map>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>
#include <utility>
#include <variant>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/overloaded.hpp"
#include "outcome.hpp"
#include "pace.h"
#include "pipelines.hpp"
#include "queue.hpp"
#include "timing.hpp"

#pragma clang assume_nonnull begin

namespace graphics::scheduling {

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr MTL4VisibilityOptions every_write = MTL4VisibilityOptionDevice | MTL4VisibilityOptionResourceAlias;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [ACCESSES]

enum class Conflict : std::uint8_t { none, shared, aliased };

struct Storage {
    id<MTLAllocation> resource;
    id<MTLAllocation> allocation;
    id<MTLAllocation> root;
    NSRange placement{};
    NSRange mapped{};
    IOSurfaceID surface{};
    bool written{};
    std::size_t step{};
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

struct Workload {
    double work{};
    double predicted{};
    double largest{};
    std::size_t dispatches{};
};

struct Workloads {
    std::map<std::shared_ptr<Timing>, Workload> entries{};
    double predicted{};

    auto add(const std::shared_ptr<Timing>& timing, double work) -> void;
    auto append(const Workloads& added) -> void;
    auto learn(double elapsed, bool trial = false) const -> void;
};

// --- [COMMANDS]

struct Command_slot {
    id<MTL4CommandAllocator> allocator{};
    id<MTL4CommandBuffer> commands{};
    id<MTLResidencySet> resident;
    id<MTL4ArgumentTable> table;
    std::array<id<MTL4ArgumentTable>, std::tuple_size_v<decltype(Draw::stages)>> stages;
    id<MTLBuffer> constants;
    dispatch_group_t commit_returned{dispatch_group_create()};
    dispatch_semaphore_t gpu_completed{dispatch_semaphore_create(0)};
    id<MTL4ComputeCommandEncoder> _Nullable encoder{};
    std::size_t constant_offset{};
    History history{};
    NSMutableSet<id<MTLAllocation>>* resources{[NSMutableSet new]};
    std::vector<std::function<void()>> encodings{};
    std::vector<Pipeline> drawn{};
    Residents own{};
    Residents in_flight{};
    Workloads workloads{};
    std::shared_ptr<std::expected<void, Failure>> completion_result{};
    id<MTL4CommandQueue> _Nullable queue{};
    std::uint64_t place{};
    std::optional<Clock> clock{};
    std::optional<Turn> turn{};
    id<NSObject> _Nullable backing{};
    std::chrono::steady_clock::time_point submitted{};
    std::chrono::steady_clock::time_point completed{};
    double occupied{};
    std::optional<double> seconds{};
    double completes{};
    NSError* _Nullable error{};
    std::expected<void, Failure> commit_result{};
    scheduling_pace pace{};
    bool timed_out{};
    bool trial{};

    static auto open(id<MTLDevice> device) -> std::expected<std::unique_ptr<Command_slot>, Failure>;

    auto retain(id<MTLAllocation> allocation) -> void;
    auto retain(const Storage& storage) -> void;

    auto retire() -> void;
    auto clear() -> void;

    auto store(std::span<const std::byte> bytes) -> std::expected<MTLGPUAddress, Failure>;

    auto order(std::span<const Storage> accesses) -> void;

    auto leave(std::span<const Storage> accesses, id<MTLFence> _Nullable fence, std::invocable auto operation) -> std::expected<void, Failure>;

    auto lend(const Framework& framework, std::span<const Storage> accesses) -> std::expected<void, Failure>;

    auto draw(const Pipelines& pipelines, const Drawing& drawing, std::span<const Storage> accesses, simd_ulong3 part) -> std::expected<void, Failure>;

    auto dispatch(const Pass& pass, const Pipeline& pipeline, std::span<const Storage> accesses, simd_ulong3 group, simd_ulong3 origin, simd_ulong3 extent) -> std::expected<void, Failure>;
};

// --- [TRANSFERS]

struct Transfer {
    std::variant<Fill, Copy> work;
    std::vector<Access> touched;
    std::size_t bytes{};
    std::size_t units{};

    auto whole() const -> std::optional<NSRange> { return units > 0U ? std::optional{NSMakeRange(0U, units)} : std::nullopt; }

    template <std::convertible_to<id> Encoder>
    auto encode(Encoder encoder, NSRange part) const -> void;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ENCODERS]

template <std::convertible_to<id> Encoder, std::invocable<Encoder> Operation>
auto with_encoder(Encoder _Nullable encoder, std::string_view subject, Operation encode) -> std::expected<void, Failure> {
    @try {
        return encoder != nil ? std::invoke(std::move(encode), encoder) : failure(nil, subject);
    } @finally {
        [encoder endEncoding];
    }
}

// --- [PACING]

auto normalized_pace(scheduling_pace pace) -> scheduling_pace;

// --- [ACCESSES]

auto storages(std::span<const Access> accesses, std::size_t step = 0U) -> std::vector<Storage>;

auto accesses_of(const Pass& pass, const Pipeline& pipeline) -> std::vector<Access>;

auto accesses_of(const Drawing& drawing) -> std::vector<Access>;

// --- [GRIDS]

auto grid_dimensions(MTLSize size) -> simd_ulong3;

auto nonempty(const Pass& pass) -> bool;

auto extent_of(const Pass& pass) -> simd_ulong3;

auto divisible_axes(const Pass& pass, const Pipeline& pipeline) -> unsigned;

auto dispatch_work(id<MTLComputePipelineState> state, simd_ulong3 group, simd_ulong3 extent, double weight) -> double;

auto threadgroup_size(const Pass& pass, const Pipeline& pipeline) -> std::expected<simd_ulong3, Failure>;

// --- [DRAWS]

auto valid_drawing(const Drawing& drawing) -> std::expected<void, Failure>;

auto extent_of(const Drawing& drawing) -> simd_ulong3;

auto work_of(const Drawing& drawing, simd_ulong3 part) -> double;

auto timing_of(const Pipelines& pipelines, const Drawing& drawing) -> std::shared_ptr<Timing>;

auto cost_of(const Pipelines& pipelines, const Drawing& drawing) -> Cost;

auto render_pass(const Drawing& drawing) -> MTLRenderPassDescriptor*;

auto record(const Pipelines& pipelines, const Drawing& drawing, id<MTLRenderCommandEncoder> encoder, id<MTLFence> _Nullable fence, NSMutableSet<id<MTLAllocation>>* retained)
    -> std::expected<std::vector<Pipeline>, Failure>;

// --- [STEPS]

inline auto pass_of(const Pass& pass) -> std::optional<const Pass&> { return pass; }

inline auto pass_of(const Step& step) -> std::optional<const Pass&> {
    return step.visit<std::optional<const Pass&>>(data::outcomes::Overloaded{
        [](const Pass& pass) static { return std::optional<const Pass&>{pass}; },
        [](const data::outcomes::One_of<Fill, Copy, Command, Framework, Mapping, Drawing> auto&) static { return std::optional<const Pass&>{}; }
    });
}

inline auto drawing_of(const Pass&) -> std::optional<const Drawing&> { return std::nullopt; }

inline auto drawing_of(const Step& step) -> std::optional<const Drawing&> { return data::outcomes::borrowed(std::get_if<Drawing>(&step)); }

auto passes_of(const auto& steps) -> std::vector<std::reference_wrapper<const Pass>> {
    std::vector<std::reference_wrapper<const Pass>> passes{};
    std::ranges::for_each(steps, [&](const auto& step) { std::ranges::for_each(pass_of(step), [&](const Pass& pass) { passes.insert(passes.end(), nonempty(pass) ? 1U : 0U, std::cref(pass)); }); });
    return passes;
}

auto kernels_of(const auto& steps) -> std::vector<Kernel> {
    std::vector<Kernel> kernels{};
    std::ranges::for_each(steps, [&](const auto& step) {
        std::ranges::for_each(pass_of(step), [&](const Pass& pass) { kernels.insert(kernels.end(), nonempty(pass) ? 1U : 0U, pass.kernel); });
        std::ranges::for_each(drawing_of(step), [&](const Drawing& drawing) { kernels.append_range(drawing.draws | std::views::transform(&Draw::kernel)); });
    });
    return kernels;
}

auto transfer_of(const Fill& fill) -> std::expected<Transfer, Failure>;

auto transfer_of(const Copy& copy) -> std::expected<Transfer, Failure>;

auto expected_seconds(const Pipelines& pipelines, const std::shared_ptr<Timing>& transfers, const Pass& pass) -> double;

auto expected_seconds(const Pipelines& pipelines, const std::shared_ptr<Timing>& transfers, const Step& step) -> double;

auto demand(const Pipelines& pipelines, const std::shared_ptr<Timing>& transfers, std::span<const Step> steps) -> std::expected<Demand, Failure>;

auto record(const Pipelines& pipelines, std::span<const std::reference_wrapper<const Pass>> passes, id<MTLComputeCommandEncoder> encoder, NSMutableSet<id<MTLAllocation>>* _Nullable retained)
    -> std::expected<Workloads, Failure>;

// --- [COMMAND_SLOTS]

auto Command_slot::leave(std::span<const Storage> accesses, id<MTLFence> _Nullable fence, std::invocable auto operation) -> std::expected<void, Failure> {
    const auto fences = filled(fence);
    order(accesses);
    [encoder barrierAfterStages:MTLStageAll beforeQueueStages:MTLStageAll visibilityOptions:every_write];
    std::ranges::for_each(fences, [&](id<MTLFence> held) { [encoder updateFence:held afterEncoderStages:MTLStageAll]; });
    [std::exchange(encoder, nil) endEncoding];
    std::invoke(std::move(operation));
    encoder = [commands computeCommandEncoder];
    std::ranges::for_each(fences, [&](id<MTLFence> held) { [encoder waitForFence:held beforeEncoderStages:MTLStageAll]; });
    [encoder barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageAll visibilityOptions:every_write];
    return encoder != nil ? std::expected<void, Failure>{} : failure(Cause::out_of_memory, "command memory ran out");
}

// --- [TRANSFER_ENCODING]

inline constexpr auto transfer_unit = 64UZ << 10U;
inline constexpr auto copied_rows = 240UZ;

template <std::convertible_to<id> Encoder>
auto Transfer::encode(Encoder encoder, NSRange part) const -> void {
    const auto start = part.location * transfer_unit;
    const auto length = std::min(part.length * transfer_unit, bytes - std::min(bytes, start));
    const auto images = [&](id<MTLTexture> from, id<MTLTexture> into) {
        const auto bands = (into.height - 1U) / copied_rows + 1U;
        const bool solid = into.textureType == MTLTextureType3D;
        const auto region = [&](std::size_t slice, MTLOrigin origin, MTLSize size) {
            [encoder copyFromTexture:from sourceSlice:slice sourceLevel:0U sourceOrigin:origin sourceSize:size toTexture:into destinationSlice:slice destinationLevel:0U destinationOrigin:origin];
        };
        const auto band = [&](std::size_t unit) {
            const auto row = unit % bands * copied_rows;
            region(unit / bands, MTLOriginMake(0U, row, 0U), MTLSizeMake(into.width, std::min(copied_rows, into.height - row), 1U));
        };
        const auto divided = [&] {
            solid ? region(0U, MTLOriginMake(0U, 0U, part.location), MTLSizeMake(into.width, into.height, part.length))
                  : void(std::ranges::for_each(std::views::iota(part.location, NSMaxRange(part)), band));
        };
        units == 1U ? [encoder copyFromTexture:from toTexture:into] : divided();
    };
    const auto rows = [](const Range& range, id<MTLTexture> image) static { return range.stride * image.height; };
    const auto loaded = [&](const Range& from, id<MTLTexture> into) {
        const auto image = rows(from, into);
        std::ranges::for_each(std::views::indices(into.arrayLength), [&](std::size_t slice) {
            [encoder copyFromBuffer:from.buffer
                       sourceOffset:from.offset + slice * image
                  sourceBytesPerRow:from.stride
                sourceBytesPerImage:image
                         sourceSize:MTLSizeMake(into.width, into.height, into.depth)
                          toTexture:into
                   destinationSlice:slice
                   destinationLevel:0U
                  destinationOrigin:MTLOriginMake(0U, 0U, 0U)];
        });
    };
    const auto read = [&](id<MTLTexture> from, const Range& into) {
        const auto image = rows(into, from);
        std::ranges::for_each(std::views::indices(from.arrayLength), [&](std::size_t slice) {
            [encoder copyFromTexture:from
                             sourceSlice:slice
                             sourceLevel:0U
                            sourceOrigin:MTLOriginMake(0U, 0U, 0U)
                              sourceSize:MTLSizeMake(from.width, from.height, from.depth)
                                toBuffer:into.buffer
                       destinationOffset:into.offset + slice * image
                  destinationBytesPerRow:into.stride
                destinationBytesPerImage:image];
        });
    };
    const auto moved = [&](const Range& from, const Range& into) {
        [encoder copyFromBuffer:from.buffer sourceOffset:from.offset + start toBuffer:into.buffer destinationOffset:into.offset + start size:length];
    };
    work.visit(data::outcomes::Overloaded{
        [&](const Fill& fill) { [encoder fillBuffer:fill.range.buffer range:NSMakeRange(fill.range.offset + start, length) value:fill.value]; },
        [&](const Copy& copy) { std::visit(data::outcomes::Overloaded{images, loaded, read, moved}, copy.from, copy.into); }
    });
}

}

#pragma clang assume_nonnull end
