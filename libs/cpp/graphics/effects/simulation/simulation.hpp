#pragma once

#import <Foundation/Foundation.h>
#include <MacTypes.h>
#include <Metal/MTLPixelFormat.h>
#include <Metal/MTLTexture.h>
#include <Metal/MTLTypes.h>
#import <Metal/Metal.h>
#include <objc/objc.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <format>
#include <initializer_list>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <utility>
#include <vector>

#include "graphics/effects/environment/fire.h"
#include "graphics/effects/simulation/domain.h"
#include "graphics/effects/simulation/fluids.h"
#include "graphics/effects/simulation/simulation.h"
#include "graphics/scheduling/outcome.hpp"
#include "graphics/scheduling/pace.h"
#include "graphics/scheduling/schedule.hpp"
#include "graphics/scheduling/transients.hpp"

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

struct simulation_error {
    simulation_status status;
    std::string message;
};

namespace graphics::simulation {

struct Spectrum {
    fire_medium medium{};
    id<MTLTexture> _Nullable table;
};

}

struct simulation_library {
    std::shared_ptr<graphics::scheduling::Machine> machine;
    id<MTL4CommandQueue> queue;
    scheduling_pace pace;
    std::shared_ptr<graphics::simulation::Spectrum> spectrum{std::make_shared<graphics::simulation::Spectrum>()};

    auto device() const -> id<MTLDevice> { return machine->device(); }

    auto schedule() const -> graphics::scheduling::Schedule { return {*machine, queue, pace}; }
};

namespace graphics::simulation {

struct Rule {
    bool holds;
    std::string reason;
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

inline auto valid(std::initializer_list<Rule> rules) -> std::expected<void, scheduling::Failure> {
    const auto* const broken = std::ranges::find(rules, false, &Rule::holds);
    return broken != rules.end() ? scheduling::failure(scheduling::Cause::invalid, broken->reason) : std::expected<void, scheduling::Failure>{};
}

template <std::invocable Operation>
auto reported(const simulation_error* _Nullable* _Nullable error, Operation operation) noexcept -> simulation_status {
    constexpr std::array statuses{
        simulation_status_done,
        simulation_status_failed,
        simulation_status_invalid,
        simulation_status_missing,
        simulation_status_unsupported,
        simulation_status_out_of_memory,
        simulation_status_endless
    };
    return scheduling::answered(error, scheduling::contain(std::move(operation)), statuses);
}

// --- [GRIDS]

constexpr auto along(MTLSize cells, std::size_t axis) -> std::size_t { return std::array{cells.width, cells.height, cells.depth}[axis]; }

constexpr auto each_axis(MTLSize cells, auto change) -> MTLSize { return {change(cells.width), change(cells.height), change(cells.depth)}; }

inline auto extent(id<MTLTexture> _Nullable texture) -> MTLSize { return {.width = texture.width, .height = texture.height, .depth = texture.depth}; }

constexpr auto dimensions(const simulation_domain& domain) -> std::array<float, 3> { return {domain.size.x, domain.size.y, domain.size.z}; }

inline auto bounded(const simulation_domain& domain) -> Rule {
    const auto paired = [](const auto& ends) static {
        const auto& [lower, upper] = ends;
        return std::max(lower, upper) <= simulation_side_periodic && (lower == simulation_side_periodic) == (upper == simulation_side_periodic);
    };
    return {
        .holds = std::ranges::all_of(dimensions(domain), [](float length) static { return length > 0.0F && std::isfinite(length); })
                 && std::ranges::all_of(std::views::zip(std::span{domain.lower}, std::span{domain.upper}), paired),
        .reason = "a domain is longer than zero on every axis, and an axis is periodic at both ends or at none"
    };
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
    return {.width = wanted(x), .height = wanted(y), .depth = wanted(z)};
}

constexpr auto count_of(MTLSize cells) -> std::size_t { return cells.width * cells.height * cells.depth; }

constexpr auto longest_of(MTLSize cells) -> std::size_t { return std::max({cells.width, cells.height, cells.depth}); }

constexpr auto within(std::uint32_t count, std::uint32_t most) -> bool { return count > 0U && count <= most; }

// --- [MEMORY]

constexpr auto volume(MTLPixelFormat format, MTLSize cells) -> scheduling::Shape { return {.format = format, .extent = cells, .type = MTLTextureType3D}; }

inline auto held_by(std::span<const scheduling::Shape> shapes) -> std::expected<void, scheduling::Failure> {
    const auto longest =
        std::ranges::max(shapes | std::views::transform([](const scheduling::Shape& shape) static { return std::max({shape.extent.width, shape.extent.height, shape.extent.depth}); }));
    return valid({{.holds = longest <= simulation_most_side, .reason = std::format("a grid takes at most {} cells along an axis", +simulation_most_side)}});
}

template <std::size_t Count>
auto volumes(id<MTLDevice> device, const std::array<scheduling::Shape, Count>& wanted) -> std::expected<std::array<id<MTLTexture>, Count>, scheduling::Failure> {
    std::array<id<MTLTexture>, Count> made{};
    const auto filled = [&](std::size_t at) { return scheduling::texture(device, wanted[at]).transform([&](id<MTLTexture> texture) { made[at] = texture; }); };
    return held_by(wanted).and_then([&] { return scheduling::each(std::views::indices(Count), filled); }).transform([&] { return made; });
}

// --- [SHAPES]

template <typename Record>
auto shapes(const Record* _Nullable first, std::size_t count) -> std::expected<Shapes, scheduling::Failure> {
    constexpr std::size_t most = std::same_as<Record, fluid_source> ? fluid_most_sources : fluid_most_obstacles;
    const auto records = viewed(first, std::min(count, most));
    const auto field = [](const simulation_shape& shape) static->id<MTLTexture> _Nullable {
        return shape.kind != simulation_shape_kind_solid ? borrowed<id<MTLTexture>>(std::bit_cast<void*>(shape.field.handle)) : nil;
    };
    const auto stated = [&](const Record& record) {
        return record.shape.kind == simulation_shape_kind_solid || (record.shape.kind <= simulation_shape_kind_picture && field(record.shape).textureType == MTLTextureType3D);
    };
    const auto placed = [&](Record record) {
        record.shape.field.handle = std::bit_cast<std::uint64_t>(field(record.shape).gpuResourceID);
        return record;
    };
    return valid({
                     {count <= most, std::format("a call takes at most {} sources and {} obstacles", +fluid_most_sources, +fluid_most_obstacles)},
                     {std::ranges::all_of(records, stated), "a shape of a stored field holds a volume texture"},
                 })
        .transform([&] {
            const auto encoded = records | std::views::transform(placed) | std::ranges::to<std::vector>();
            auto fields = records | std::views::transform([&](const Record& record) { return field(record.shape); }) | std::views::filter([](id<MTLTexture> _Nullable held) static {
                return held != nil;
            }) | std::ranges::to<std::vector<id<MTLAllocation>>>();
            return Shapes{.records = std::as_bytes(std::span{encoded}) | std::ranges::to<std::vector>(), .fields = std::move(fields), .count = static_cast<std::uint32_t>(records.size())};
        });
}

// --- [PASSES]

inline auto cleared(id<MTLTexture> _Nullable cells) -> scheduling::Pass { return {.kernel = {.name = "simulation_clear"}, .grid = extent(cells), .textures = {cells}}; }

inline auto walled(const simulation_domain& domain, const Shapes& obstacles, id<MTLTexture> _Nullable faces, id<MTLTexture> _Nullable walls) -> scheduling::Pass {
    return {
        .kernel = {.name = "fluid_boundaries"},
        .grid = extent(faces),
        .textures = {faces, walls},
        .arguments = {{.slot = 0U, .value = scheduling::bytes(fluid_step{.domain = domain, .obstacles = obstacles.count})}, {.slot = 1U, .value = obstacles.records}},
        .reached = obstacles.fields,
        .weight = static_cast<double>(obstacles.count)
    };
}

}

#pragma clang assume_nonnull end
