#pragma once

#include <algorithm>
#include <array>
#include <bit>
#include <concepts>
#include <cstdint>
#include <expected>
#include <initializer_list>
#include <ranges>
#include <span>
#include <vector>

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "domain.h"
#include "graphics/scheduling/limits.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/fields/pictures.h"
#include "graphics/shading/numerics/fourier.h"

namespace graphics::simulation {

// --- [TYPES] ---------------------------------------------------------------------------

struct Quantity {
    std::uint32_t role{};
    parameter_unit unit{parameter_unit_one};
    float scale{1.0F};
    float offset{};
    std::uint32_t first{};
    std::uint32_t lanes{1U};
    std::uint32_t weight{};
    std::uint32_t staggered{};
};

struct Fourier_grid {
    std::uint32_t length{1U};
    std::uint32_t rows{1U};
    std::uint32_t planes{1U};
    std::uint32_t samples{32U * shading_fourier_radix};

    auto transform(scheduling::Plan& plan, scheduling::Control_name function, scheduling::Resource into, scheduling::Resource from, const scheduling::Reads& reads) const -> void {
        const auto lanes = std::max(length / shading_fourier_radix, 1U);
        const auto lines = std::clamp(samples / std::max(length, shading_fourier_radix), 1U, rows);
        const auto cut = planes > 1U ? static_cast<scheduling_axis_flags>(scheduling_axis_flags_y | scheduling_axis_flags_z) : scheduling_axis_flags_y;
        const auto inplace = into == from;
        const auto target = scheduling::texture(0U, into, inplace ? scheduling_access_updated : scheduling_access_written);
        const auto scratch = scheduling::memory(0U, std::uint64_t{2U} * length * lines * sizeof(packed_float4));
        plan.add({.function = function.text, .grid = {lanes, rows, planes}, .group = {lanes, lines, 1U}, .cut = cut},
            inplace ? std::vector{target, scratch} : std::vector{target, scheduling::texture(1U, from), scratch},
            reads);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CELLS]

constexpr auto divisible_side(std::uint32_t count) -> std::uint64_t {
    const auto multiple = [count](std::uint64_t base) { return base * std::bit_ceil((count + base - 1U) / base); };
    return std::min({multiple(1U), multiple(6U), multiple(10U)});
}

constexpr auto dimensions(const simulation_domain& domain) -> std::array<float, 3> { return {domain.size.x, domain.size.y, domain.size.z}; }

inline auto resolved(const simulation_domain& domain, float cell) -> std::array<std::uint32_t, 3> {
    std::array<std::uint32_t, 3> cells{};
    simulation_domain_cells_read(&domain, cell, cells.data());
    return cells;
}

auto spacing_of(const simulation_domain& domain, const std::array<std::uint32_t, 3>& cells) -> std::array<float, 3>;

auto narrowest(const simulation_domain& domain, const std::array<std::uint32_t, 3>& cells) -> float;

auto bounded(const simulation_domain& domain) -> std::expected<void, scheduling_refusal>;

auto bounded(const simulation_domain& domain, std::span<const std::uint32_t, 3> cells) -> std::expected<void, scheduling_refusal>;

auto field_of(const simulation_domain& domain, const std::array<std::uint32_t, 3>& cells, const Quantity& quantity, double time) -> field_picture;

// --- [PASSES]

constexpr auto grid_of(scheduling_format format, const std::array<std::uint32_t, 3>& cells, scheduling_resource_kind kind = scheduling_resource_kind_volume) -> scheduling_resource {
    return {.kind = kind, .format = format, .extent = {cells[0], cells[1], cells[2]}};
}

auto inputs_of(scheduling::Plan& plan, const std::array<std::uint32_t, 3>& cells, std::convertible_to<std::uint32_t> auto... roles) {
    const auto grid = grid_of(scheduling_format_any, cells);
    return std::array{plan.supplied(roles, grid)...};
}

auto run(scheduling::Plan& plan,
    scheduling::Control_name function,
    const std::array<std::uint32_t, 3>& cells,
    std::initializer_list<scheduling::Resource> targets,
    const scheduling::Reads& reads = {},
    double weight = 1.0,
    scheduling_access access = scheduling_access_written) -> void;

template <std::unsigned_integral Count, typename State>
auto evolve(Count count, State start, State finish, const auto& scratch, const auto& advance) -> void {
    const std::array drafts{count > 1U ? scratch() : State{}, count > 2U ? scratch() : State{}};
    std::ranges::for_each(std::views::indices(count), [&](Count index) {
        const auto before = index == 0U ? start : drafts[(index - 1U) % drafts.size()];
        const auto after = index + 1U == count ? finish : drafts[index % drafts.size()];
        advance(before, after, index);
    });
}

}
