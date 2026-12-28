#pragma once

#import <Metal/Metal.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <format>
#include <optional>
#include <ranges>
#include <span>
#include <vector>

#include "data/outcomes/traversal.hpp"
#include "domain.h"
#include "graphics/scheduling/outcome.hpp"
#include "graphics/scheduling/schedule.hpp"
#include "graphics/scheduling/transients.hpp"
#include "graphics/shading/fields/pictures.h"
#include "graphics/simulation/fluids/flow.h"
#include "library.hpp"

#pragma clang assume_nonnull begin

namespace graphics::simulation {

// --- [TYPES] ---------------------------------------------------------------------------

struct Shapes {
    std::vector<std::byte> records;
    std::vector<id<MTLAllocation>> fields;
    std::uint32_t count;
};

struct Enclosure {
    id<MTLTexture> _Nullable faces{};
    id<MTLTexture> _Nullable walls{};
    id<MTLTexture> _Nullable skins{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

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

// --- [MEMORY]

constexpr auto volume(MTLPixelFormat format, MTLSize cells) -> scheduling::Shape { return {.format = format, .extent = cells, .type = MTLTextureType3D}; }

inline auto allocatable(MTLSize cells) -> std::expected<MTLSize, scheduling::Failure> {
    return valid({{.holds = longest_of(cells) <= simulation_most_side, .reason = std::format("a grid takes at most {} cells along an axis", +simulation_most_side)}}).transform([&] { return cells; });
}

// --- [FIELDS]

inline auto field_of(id<MTLTexture> texture, const simulation_domain& domain, std::uint32_t slot, double time) -> field_picture {
    const auto beyond = [&](std::size_t axis) {
        const auto lower = std::span{domain.lower}[axis];
        const bool held = along(extent(texture), axis) == 1U || (lower == simulation_side_closed && std::span{domain.upper}[axis] == simulation_side_closed);
        return lower == simulation_side_periodic ? metal_wrap_mode_code_periodic : held ? metal_wrap_mode_code_clamp : metal_wrap_mode_code_black;
    };
    return {
        .picture = {.texture = (__bridge void*)texture, .content = field_picture_content_data, .form = field_picture_form_volume, .slot = slot},
        .place = {.basis = field_basis_site},
        .extent = domain.size,
        .sides = {beyond(0U), beyond(1U), beyond(2U)},
        .unit = parameter_unit_one,
        .scale = 1.0F,
        .lanes = 1U,
        .time = static_cast<float>(time)
    };
}

// --- [SHAPES]

template <typename Record>
auto shapes(std::span<const Record> records) -> std::expected<Shapes, scheduling::Failure> {
    constexpr std::size_t most = std::same_as<Record, simulation_fluid_source> ? +simulation_most_sources : +simulation_most_bodies;
    const auto field = [](const simulation_shape& shape) static->id<MTLTexture> _Nullable {
        return shape.kind != simulation_shape_kind_solid ? (__bridge id<MTLTexture>)std::bit_cast<void*>(shape.field.handle) : nil;
    };
    const auto stated = [&](const Record& record) {
        return record.shape.kind == simulation_shape_kind_solid || (record.shape.kind <= simulation_shape_kind_picture && field(record.shape).textureType == MTLTextureType3D);
    };
    const auto placed = [&](Record record) {
        record.shape.field.handle = std::bit_cast<std::uint64_t>(field(record.shape).gpuResourceID);
        return record;
    };
    return valid({
                     {records.size() <= most, std::format("a call takes at most {} sources and {} bodies", +simulation_most_sources, +simulation_most_bodies)},
                     {std::ranges::all_of(records, stated), "a shape of a stored field holds a volume texture"},
                 })
        .transform([&] {
            const auto encoded = records | std::views::transform(placed) | std::ranges::to<std::vector>();
            auto fields =
                records | std::views::transform([&](const Record& record) { return scheduling::filled(field(record.shape)); }) | std::views::join | std::ranges::to<std::vector<id<MTLAllocation>>>();
            return Shapes{.records = std::as_bytes(std::span{encoded}) | std::ranges::to<std::vector>(), .fields = std::move(fields), .count = static_cast<std::uint32_t>(records.size())};
        });
}

// --- [PASSES]

inline auto cleared(id<MTLTexture> _Nullable cells) -> scheduling::Pass { return {.kernel = {.name = "simulation_clear"}, .grid = extent(cells), .textures = {cells}}; }

inline auto walled(const simulation_domain& domain, const Shapes& bodies, const Enclosure& enclosure, float rest = 0.0F) -> scheduling::Pass {
    return {
        .kernel = {.name = "simulation_walls"},
        .grid = extent(enclosure.faces),
        .textures = {enclosure.faces, enclosure.walls, enclosure.skins},
        .arguments = {{.slot = 0U, .value = scheduling::bytes(simulation_standing{.domain = domain, .bodies = bodies.count, .rest = rest})}, {.slot = 1U, .value = bodies.records}},
        .reached = bodies.fields,
        .weight = static_cast<double>(bodies.count)
    };
}

}

#pragma clang assume_nonnull end
