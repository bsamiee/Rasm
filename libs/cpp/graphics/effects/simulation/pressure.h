#pragma once

#include "domain.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { pressure_bottom_cells = 1024 };

typedef enum pressure_constant : uint32_t {
    pressure_constant_blank,
    pressure_constant_corrected,
    pressure_constant_axis,
    pressure_constant_cells,
    pressure_constant_forward,
    pressure_constant_inverse
} pressure_constant;

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct pressure_sweep {
    simulation_domain domain;
    uint32_t parity;
} pressure_sweep;

typedef struct pressure_bottom_solve {
    simulation_domain domain;
    uint32_t sweeps;
    float relaxation;
} pressure_bottom_solve;

static_assert(sizeof(pressure_sweep) == 40U && alignof(pressure_sweep) == 4U);
static_assert(sizeof(pressure_bottom_solve) == 44U && alignof(pressure_bottom_solve) == 4U);
