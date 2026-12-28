#pragma once

#include <array>
#include <cstdint>
#include <expected>
#include <span>
#include <vector>

#include "domain.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"

namespace graphics::simulation {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CELLS]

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

// --- [PASSES]

constexpr auto grid_of(scheduling_format format, const std::array<std::uint32_t, 3>& cells, scheduling_resource_kind kind = scheduling_resource_kind_volume) -> scheduling_resource {
    return {.kind = kind, .format = format, .extent = {cells[0], cells[1], cells[2]}};
}

auto run(scheduling::Plan& plan,
    const char* function,
    const std::array<std::uint32_t, 3>& cells,
    const std::vector<scheduling::Resource>& targets,
    const scheduling::Reads& reads = {},
    double weight = 1.0,
    scheduling_access access = scheduling_access_written) -> void;

}
