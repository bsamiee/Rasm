#pragma once

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <initializer_list>
#include <memory>
#include <new>
#include <ranges>
#include <span>
#include <string>
#include <utility>
#include <vector>

#include "graphics/effects/simulation/simulation.h"
#include "graphics/scheduling/schedule.hpp"

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

struct simulation_error {
    std::string message;
};

struct simulation_library {
    std::shared_ptr<graphics::scheduling::Machine> machine;
    scheduling_pace pace;
};

namespace graphics::simulation {

struct Rule {
    bool holds;
    const char* reason;
};

struct Volume {
    MTLPixelFormat format;
    MTLSize cells;
};

struct Shapes {
    std::vector<std::byte> records;
    std::vector<id<MTLAllocation>> fields;
    std::uint32_t count;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [BOUNDARY]

template <typename Object>
auto borrowed(void* _Nullable object) -> Object {
    return (__bridge Object)object;
}

template <typename Item>
auto viewed(Item* _Nullable first [[clang::lifetimebound]], std::size_t length) -> std::span<Item> {
#pragma clang unsafe_buffer_usage begin
    return {first, first != nullptr ? length : 0U};
#pragma clang unsafe_buffer_usage end
}

inline auto valid(std::initializer_list<Rule> rules) -> scheduling::Outcome<> {
    const auto* const broken = std::ranges::find(rules, false, &Rule::holds);
    return broken != rules.end() ? scheduling::failure(scheduling::Cause::invalid, broken->reason) : scheduling::Outcome<>{};
}

template <std::invocable Operation>
auto reported(const simulation_error* _Nullable* _Nullable error, Operation operation) noexcept -> simulation_status {
    constexpr std::array statuses{
        simulation_status_failed, simulation_status_invalid, simulation_status_missing, simulation_status_unsupported, simulation_status_out_of_memory, simulation_status_endless
    };
    static_assert(statuses.size() == std::to_underlying(scheduling::Cause::endless) + 1U);
    auto outcome = scheduling::contain(std::move(operation));
    std::ranges::for_each(viewed(error, 1U), [&](const simulation_error* _Nullable& slot) { slot = outcome ? nullptr : new (std::nothrow) simulation_error{.message = std::move(outcome.error().message)}; });
    return outcome ? simulation_status_done : statuses[std::to_underlying(outcome.error().cause)];
}

// --- [GRIDS]

constexpr auto along(MTLSize cells, std::size_t axis) -> std::size_t { return std::array{cells.width, cells.height, cells.depth}[axis]; }

constexpr auto each_axis(MTLSize cells, auto change) -> MTLSize { return {change(cells.width), change(cells.height), change(cells.depth)}; }

inline auto extent(id<MTLTexture> texture) -> MTLSize { return {texture.width, texture.height, texture.depth}; }

constexpr auto dimensions(const simulation_domain& domain) -> std::array<float, 3> { return {domain.size.x, domain.size.y, domain.size.z}; }

inline auto bounded(const simulation_domain& domain) -> Rule {
    const auto paired = [](const auto& ends) static {
        const auto& [lower, upper] = ends;
        return std::max(lower, upper) <= simulation_side_periodic && (lower == simulation_side_periodic) == (upper == simulation_side_periodic);
    };
    return {.holds = std::ranges::all_of(dimensions(domain), [](float length) static { return length > 0.0F && std::isfinite(length); })
                     && std::ranges::all_of(std::views::zip(std::span{domain.lower}, std::span{domain.upper}), paired),
        .reason = "a domain is longer than zero on every axis, and an axis is periodic at both ends or at none"};
}

inline auto resolved(const simulation_domain& domain, float cell) -> MTLSize {
    constexpr auto most = static_cast<float>(simulation_most_side + 1);
    const auto halving = [](std::size_t count) static {
        constexpr auto odd_parts = 3U * 5U;
        const auto odd = count >> static_cast<std::size_t>(std::countr_zero(count));
        return count == 1U || (count % 2U == 0U && odd < odd_parts && odd_parts % odd == 0U);
    };
    const auto wanted = [&](float length) {
        const auto count = static_cast<std::size_t>(std::clamp(std::round(length / cell), 1.0F, most));
        return *std::ranges::find_if(std::views::iota(count, 2U * count + 1U), halving);
    };
    const auto [x, y, z] = dimensions(domain);
    return {wanted(x), wanted(y), wanted(z)};
}

// --- [MEMORY]

inline auto fits(id<MTLDevice> device, std::size_t length) -> bool { return device.currentAllocatedSize + length <= device.recommendedMaxWorkingSetSize; }

inline auto buffer(id<MTLDevice> device, std::size_t length, MTLResourceOptions options) -> scheduling::Outcome<id<MTLBuffer>> {
    const bool roomy = length <= device.maxBufferLength && fits(device, length);
    return scheduling::required(roomy ? [device newBufferWithLength:length options:options] : nil, nil, "a buffer of this size does not fit in memory", scheduling::Cause::out_of_memory);
}

inline auto volume(id<MTLDevice> device, const Volume& wanted) -> scheduling::Outcome<id<MTLTexture>> {
    MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor new];
    descriptor.textureType = MTLTextureType3D;
    descriptor.pixelFormat = wanted.format;
    descriptor.width = wanted.cells.width;
    descriptor.height = wanted.cells.height;
    descriptor.depth = wanted.cells.depth;
    descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    descriptor.storageMode = MTLStorageModePrivate;
    return valid({{std::max({wanted.cells.width, wanted.cells.height, wanted.cells.depth}) <= simulation_most_side, "a grid takes at most 2,048 cells along an axis"}}).and_then([&] {
        const bool roomy = fits(device, [device heapTextureSizeAndAlignWithDescriptor:descriptor].size);
        return scheduling::required(roomy ? [device newTextureWithDescriptor:descriptor] : nil, nil, "a grid of this size does not fit in memory", scheduling::Cause::out_of_memory);
    });
}

template <std::size_t Count>
auto volumes(id<MTLDevice> device, const std::array<Volume, Count>& wanted) -> scheduling::Outcome<std::array<id<MTLTexture>, Count>> {
    std::array<id<MTLTexture>, Count> made{};
    return scheduling::each(std::views::indices(Count), [&](std::size_t at) { return volume(device, wanted[at]).transform([&](id<MTLTexture> texture) { made[at] = texture; }); }).transform([&] { return made; });
}

// --- [SHAPES]

template <typename Record>
auto shapes(std::span<const Record> records) -> scheduling::Outcome<Shapes> {
    const auto field = [](const simulation_shape& shape) static { return shape.kind != simulation_shape_kind_solid ? borrowed<id<MTLTexture>>(std::bit_cast<void*>(shape.field.handle)) : nil; };
    const auto stated = [&](const Record& record) {
        return record.shape.kind == simulation_shape_kind_solid || (record.shape.kind <= simulation_shape_kind_coverage && field(record.shape).textureType == MTLTextureType3D);
    };
    const auto placed = [&](Record record) {
        record.shape.field.handle = std::bit_cast<std::uint64_t>(field(record.shape).gpuResourceID);
        return record;
    };
    return valid({{std::ranges::all_of(records, stated), "a shape of a stored field holds a volume texture"}}).transform([&] {
        const auto encoded = records | std::views::transform(placed) | std::ranges::to<std::vector>();
        auto fields = records | std::views::transform([&](const Record& record) { return field(record.shape); }) | std::views::filter([](id<MTLTexture> _Nullable held) static { return held != nil; })
                      | std::ranges::to<std::vector<id<MTLAllocation>>>();
        return Shapes{.records = std::as_bytes(std::span{encoded}) | std::ranges::to<std::vector>(), .fields = std::move(fields), .count = static_cast<std::uint32_t>(records.size())};
    });
}

// --- [PASSES]

inline auto cleared(id<MTLTexture> cells) -> scheduling::Pass { return {.kernel = {"simulation_clear"}, .grid = extent(cells), .textures = {cells}}; }

inline auto walled(const simulation_domain& domain, const Shapes& obstacles, id<MTLTexture> faces, id<MTLTexture> walls) -> scheduling::Pass {
    return {
        .kernel = {"fluid_boundaries"},
        .grid = extent(faces),
        .textures = {faces, walls},
        .arguments = {{0U, scheduling::bytes(fluid_step{.domain = domain, .obstacles = obstacles.count})}, {1U, obstacles.records}},
        .reached = obstacles.fields
    };
}

}

#pragma clang assume_nonnull end
