#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/simulation/domain.h"

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct simulation_growth_ground {
    simulation_domain domain MEANING("Box growth stays in, from a first corner at 0. An axis shorter than one step is flat, and one periodic at both ends repeats");
    uint32_t cells MEANING("Cells of the lists along each axis")[3];
    const float* _Nullable openness MEANING("Share of open ground in each cell, along x, then y, then z. 0 is a wall. Null leaves the whole box open");
    const float* _Nullable opening MEANING("Seconds at which each cell opens to growth, as the arrival of another growth does. Null opens all at the start");
} simulation_growth_ground;

typedef struct simulation_growth_tip {
    packed_float3 position PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Where it starts in the box");
    packed_float3 heading MEANING("Direction it sets out in. 0 leaves that to what draws it");
    float time PARAMETER(parameter_unit_second, 0.0F, __FLT_MAX__, "When it starts");
} simulation_growth_tip;

typedef struct simulation_growth_girth {
    float tip PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Radius of a growing tip");
    float widest PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Radius no branch grows beyond");
    float power PARAMETER(parameter_unit_one, 1.0F, 8.0F, "Radii raised to this power add up at a fork. 2 keeps the area of the cut, as trees do, and 3 the effort of the flow, as vessels do")
        USUAL(1.8F, 3.0F);
    float thickening PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Radius gained for each meter back from the tip") USUAL(0.0F, 0.01F);
} simulation_growth_girth;

static_assert(sizeof(simulation_growth_ground) == 64U && alignof(simulation_growth_ground) == 8U && __builtin_offsetof(simulation_growth_ground, openness) == 48U);
static_assert(sizeof(simulation_growth_tip) == 28U && alignof(simulation_growth_tip) == 4U && sizeof(simulation_growth_girth) == 16U);

#pragma clang assume_nonnull end
