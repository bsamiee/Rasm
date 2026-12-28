#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/simulation/domain.h"
#ifndef __METAL_VERSION__
#include <array>
#include <cstddef>
#include <cstdint>
#include <vector>

#include "graphics/scheduling/plan.hpp"
#endif

#ifndef __METAL_VERSION__
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { pressure_bottom_cells = 1024, pressure_bottom_lanes = 512, pressure_most_sweeps = 64, pressure_longest_line = 1024 };

typedef enum pressure_constant : uint32_t {
    pressure_constant_blank,
    pressure_constant_corrected,
    pressure_constant_axis,
    pressure_constant_cells,
    pressure_constant_forward,
    pressure_constant_inverse
} pressure_constant;

typedef enum pressure_sum : uint32_t { pressure_sum_curved, pressure_sum_gained, pressure_sums } pressure_sum;

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct pressure_sweep {
    simulation_domain domain;
    uint32_t parity;
} pressure_sweep;

typedef struct pressure_bottom_solve {
    simulation_domain domain;
    uint32_t sweeps PARAMETER(parameter_unit_one, 1, pressure_most_sweeps, "Times every cell relaxes");
    float relaxation PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Share of the change each relaxation takes") USUAL(1.0F, 1.9F);
} pressure_bottom_solve;

static_assert(pressure_bottom_cells % pressure_bottom_lanes == 0);
static_assert(sizeof(pressure_sweep) == 52U && alignof(pressure_sweep) == 4U);
static_assert(sizeof(pressure_bottom_solve) == 56U && alignof(pressure_bottom_solve) == 4U);

#ifndef __METAL_VERSION__
}

#pragma clang assume_nonnull begin

namespace graphics::simulation {

struct Level {
    std::array<std::uint32_t, 3> cells;
    scheduling_resource_kind kind;
    scheduling::Resource faces;
    scheduling::Resource drains{};
};

struct Equation {
    scheduling::Resource pressure;
    scheduling::Resource source;
};

class Multigrid {
public:
    Multigrid(scheduling::Plan& plan, const simulation_domain& domain, const Level& finest);

    auto cycle(scheduling::Plan& plan, const Equation& equation, bool guessed) const -> void { cycle(plan, equation, guessed, 0U); }

private:
    auto cycle(scheduling::Plan& plan, const Equation& equation, bool guessed, std::size_t level) const -> void;
    auto descend(scheduling::Plan& plan, const Equation& equation, bool guessed, std::size_t level) const -> void;
    auto settle(scheduling::Plan& plan, const Equation& equation) const -> void;

    simulation_domain domain_;
    std::vector<Level> levels_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto grid_of(scheduling_format format, const std::array<std::uint32_t, 3>& cells, scheduling_resource_kind kind = scheduling_resource_kind_volume) -> scheduling_resource;

auto longest_line(const simulation_domain& domain, const std::array<std::uint32_t, 3>& cells) -> std::uint32_t;

auto solve_spectrally(scheduling::Plan& plan, const simulation_domain& domain, const std::array<std::uint32_t, 3>& cells, const Equation& equation) -> void;

}

#pragma clang assume_nonnull end

#endif
