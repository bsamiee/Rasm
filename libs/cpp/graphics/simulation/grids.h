#pragma once

#include "data/parameters/parameter.h"

#include "domain.h"

#ifndef __METAL_VERSION__
#include <stdint.h>
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { simulation_pressure_axis, simulation_pressure_cells, simulation_pressure_forward, simulation_pressure_inverse };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct simulation_standing {
    simulation_domain domain;
    uint32_t bodies MEANING("Bodies bound beside the record");
    float time MEANING("Time fields are read at");
    float interval MEANING("Time over which they are averaged");
} simulation_standing;

static_assert(sizeof(simulation_standing) == 60U && alignof(simulation_standing) == 4U && __builtin_offsetof(simulation_standing, bodies) == 48U);
