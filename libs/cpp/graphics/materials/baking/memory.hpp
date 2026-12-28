#pragma once

#include <cstdint>

#include "domain.hpp"
#include "stages.hpp"
#include "surveys.hpp"

namespace graphics::materials {

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr auto surface_share = 0.25;

// --- [TYPES] ---------------------------------------------------------------------------

struct Memory_plan {
    Texels part{};
    double peak{};
    double least{};
    double kept{};
};

struct Plan_cost {
    double seconds{};
    std::uint32_t parts{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto side_for(const Stages& stages, double budget, std::uint32_t reduction) -> std::uint32_t;

auto plan_memory(const Stages& stages, double budget) -> Memory_plan;

auto cost_of(const Stages& stages, const Memory_plan& plan, Texels piece, float share) -> Plan_cost;

}
