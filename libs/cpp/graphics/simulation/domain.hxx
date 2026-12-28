#pragma once

#include <array>
#include <bit>
#include <cstdint>
#include <expected>
#include <span>
#include <string>
#include <vector>

#include "data/parameters/parameter.h"
#include "domain.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/fields/pictures.h"

namespace graphics::simulation {

// --- [TYPES] ---------------------------------------------------------------------------

struct Quantity {
    std::uint32_t role;
    parameter_unit unit{parameter_unit_one};
    float scale{1.0F};
    float offset{};
    std::uint32_t first{};
    std::uint32_t lanes{1U};
    std::uint32_t weight{};
    std::uint32_t staggered{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CELLS]

constexpr auto halves(std::uint32_t count) -> bool {
    constexpr auto odd_parts = 3U * 5U;
    const auto odd = count > 0U ? count >> static_cast<std::uint32_t>(std::countr_zero(count)) : odd_parts;
    return count == 1U || (count % 2U == 0U && odd < odd_parts && odd_parts % odd == 0U);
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

auto run(scheduling::Plan& plan,
    const std::string& function,
    const std::array<std::uint32_t, 3>& cells,
    const std::vector<scheduling::Resource>& targets,
    const scheduling::Reads& reads = {},
    double weight = 1.0,
    scheduling_access access = scheduling_access_written) -> void;

}
