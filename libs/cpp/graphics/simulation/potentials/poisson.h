#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/simulation/domain.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { pressure_bottom_cells = 1024, pressure_bottom_lanes = 512, pressure_most_sweeps = 64, pressure_longest_line = 1024, simulation_most_cycles = 32 };

typedef enum __attribute__((enum_extensibility(closed))) pressure_constant : uint32_t {
    pressure_constant_blank,
    pressure_constant_corrected,
    pressure_constant_axis,
    pressure_constant_cells,
    pressure_constant_forward,
    pressure_constant_inverse
} pressure_constant;

typedef enum __attribute__((enum_extensibility(closed))) pressure_sum : uint32_t { pressure_sum_curved, pressure_sum_gained, pressure_sum_aligned, pressure_sums } pressure_sum;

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
