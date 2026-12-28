#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(motion) simulation_liquid_matter {
    packed_float3 gravity PARAMETER(parameter_unit_meter_per_second_squared, -__FLT_MAX__, __FLT_MAX__, "Acceleration of a falling drop");
    float density PARAMETER(parameter_unit_kilogram_per_cubic_meter, 1.0F, 20000.0F, "Mass of a cubic meter, 998 for water");
    float viscosity PARAMETER(parameter_unit_pascal_second, 0.0F, 1.0e6F, "Resistance to flow, 0.001 for water, 1 for oil");
    float tension PARAMETER(parameter_unit_newton_per_meter, 0.0F, 1.0F, "Surface tension");
    float contact PARAMETER(parameter_unit_radian, 0.0F, 3.1416F, "Angle at a wall. A smaller angle wets it");
    float spin PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the affine velocity kept after each transfer");
    float mixing PARAMETER(parameter_unit_square_meter_per_second, 0.0F, 1.0F, "Spread of color and heat");
    float rest PARAMETER(parameter_unit_one, 0x1p-10F, __FLT_MAX__, "Particles to a cell at rest") USUAL(1.0F, 8.0F);
    float restitution PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its speed it keeps as it leaves a wall");
    float onset PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the particles at rest at which its surface lies");
    float fastest PARAMETER(parameter_unit_meter_per_second, 0.0F, __FLT_MAX__, "Limit on speed. Zero leaves the speed alone");
} simulation_liquid_matter;
