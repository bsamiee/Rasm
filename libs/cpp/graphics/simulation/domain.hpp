#pragma once

#include <array>
#include <cstdint>
#include <expected>
#include <span>

#include "domain.h"
#include "graphics/scheduling/plan.h"

namespace graphics::simulation {

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto dimensions(const simulation_domain& domain) -> std::array<float, 3> { return {domain.size.x, domain.size.y, domain.size.z}; }

inline auto resolved(const simulation_domain& domain, float cell) -> std::array<std::uint32_t, 3> {
    std::array<std::uint32_t, 3> cells{};
    simulation_domain_cells_read(&domain, cell, cells.data());
    return cells;
}

auto bounded(const simulation_domain& domain) -> std::expected<void, scheduling_refusal>;

auto bounded(const simulation_domain& domain, std::span<const std::uint32_t, 3> cells) -> std::expected<void, scheduling_refusal>;

}
