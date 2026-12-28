#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <array>
#include <cstdint>

#include "graphics/imaging/potentials/multigrid.hxx"
#include "graphics/scheduling/plan.hxx"
#include "graphics/simulation/domain.h"

extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { pressure_longest_line = 1024 };

typedef enum pressure_constant : uint32_t { pressure_constant_axis, pressure_constant_cells, pressure_constant_forward, pressure_constant_inverse } pressure_constant;

#ifndef __METAL_VERSION__
}

#pragma clang assume_nonnull begin

namespace graphics::simulation {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto box_of(const simulation_domain& domain, simulation_side edge = simulation_side_open) -> multigrid_box;

auto longest_line(const simulation_domain& domain, const std::array<std::uint32_t, 3>& cells) -> std::uint32_t;

auto solve_spectrally(scheduling::Plan& plan, const simulation_domain& domain, const std::array<std::uint32_t, 3>& cells, const imaging::Multigrid::Equation& equation) -> void;

}

#pragma clang assume_nonnull end

#endif
