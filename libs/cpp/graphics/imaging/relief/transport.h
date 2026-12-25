#pragma once

#include "../../shading/parameter.h"
#include "../../shading/primitives.h"
#include "domain.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum Transport_code : uint32_t { transport_code_average, transport_code_highest, transport_code_lowest } Transport_code;

typedef struct Relief_downslope {
    Relief_domain domain;
    packed_float2 drift MEANING("Slope of the mean plane downhill, 0 on a floor and (0, 1) on a wall, y down");
    float radius PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Radius of the disc slopes are averaged over") USUAL(0.0005F, 0.02F);
    float steepness PARAMETER(parameter_unit_one, 0.0F, 1.0e6F, "Slope at which half the distance is covered, 0 moving everything alike") USUAL(0.0F, 0.5F);
} Relief_downslope;

typedef struct Relief_transport {
    Relief_domain domain;
    float angle PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Turn from the flow, a quarter turn following contours");
    float distance PARAMETER(parameter_unit_meter, -10.0F, 10.0F, "Path followed where the flow has length 1, negative to carry against it") USUAL(0.001F, 0.5F);
    float decay PARAMETER(parameter_unit_meter, 0.0F, 1.0e6F, "Distance over which a load falls to 1/e") USUAL(0.001F, 1.0F);
    uint32_t steps PARAMETER(parameter_unit_one, 1, relief_steps, "Samples along the path") USUAL(8, 32);
    uint32_t channel PARAMETER(parameter_unit_one, 0, 3, "Channel of the first plane that ranks texels");
    Transport_code carried MEANING("Mean along the path, or its highest or lowest value");
} Relief_transport;

static_assert(sizeof(Relief_downslope) == 32U && alignof(Relief_downslope) == 4U);
static_assert(sizeof(Relief_transport) == 40U && alignof(Relief_transport) == 4U);
static_assert(__builtin_offsetof(Relief_downslope, radius) == 24U && __builtin_offsetof(Relief_transport, steps) == 28U);
