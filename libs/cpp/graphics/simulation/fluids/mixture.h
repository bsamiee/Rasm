#pragma once

#include "data/parameters/parameter.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(motion) simulation_mixture {
    float density PARAMETER(parameter_unit_kilogram_per_cubic_meter, 0.0F, __FLT_MAX__, "Density of a second fluid. Zero for the first fluid alone");
    float viscosity PARAMETER(parameter_unit_square_meter_per_second, 0.0F, __FLT_MAX__, "Kinematic viscosity of the second fluid at rest");
    float tension PARAMETER(parameter_unit_newton_per_meter, 0.0F, __FLT_MAX__, "Tension of a clean interface");
    float angle PARAMETER(parameter_unit_radian, 0.0F, 3.1415927F, "Contact angle measured through the second fluid");
    float saturation PARAMETER(parameter_unit_kilogram_per_cubic_meter, 0.0F, __FLT_MAX__, "Concentration of carried dye that halves the tension. Zero leaves it constant");
    float shear PARAMETER(parameter_unit_per_second, 0.0F, __FLT_MAX__, "Shear rate at which the first fluid starts to thin. Zero for constant viscosity");
    float thinning PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Power by which its viscosity falls above that rate");
    float second_shear PARAMETER(parameter_unit_per_second, 0.0F, __FLT_MAX__, "Shear rate at which the second fluid starts to thin");
    float second_thinning PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Power by which the second viscosity falls");
    float gap PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Separation of parallel plates in a depth-averaged flow. Zero leaves the fluid unconfined") USUAL(0.0F, 0.01F);
} simulation_mixture;
