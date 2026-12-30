#pragma once

#include <array>
#include <cstdint>

#include "graphics/imaging/potentials/multigrid.hxx"
#include "graphics/scheduling/plan.hxx"
#include "graphics/simulation/domain.h"

#pragma clang assume_nonnull begin

namespace graphics::simulation {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto box_of(const simulation_domain& domain, simulation_side edge = simulation_side_open) -> multigrid_box;

auto longest_line(const simulation_domain& domain, const std::array<std::uint32_t, 3>& cells) -> std::uint32_t;

auto solve_spectrally(scheduling::Plan& plan, const simulation_domain& domain, const std::array<std::uint32_t, 3>& cells, const imaging::Multigrid::Equation& equation) -> void;

}

#pragma clang assume_nonnull end
