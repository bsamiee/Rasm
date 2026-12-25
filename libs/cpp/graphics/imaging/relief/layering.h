#pragma once

#include "../../shading/parameter.h"
#include "domain.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Relief_layering {
    Relief_domain domain;
    float offset PARAMETER(parameter_unit_meter, -10.0F, 10.0F, "Height added to the second surface") USUAL(-0.02F, 0.02F);
    float transition PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Height difference over which one surface gives way to the other") USUAL(0.0F, 0.005F);
    float radius PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Reach of the shade where the surfaces meet, 0 for none") USUAL(0.0F, 0.01F);
} Relief_layering;

static_assert(sizeof(Relief_layering) == 28U && alignof(Relief_layering) == 4U);
static_assert(__builtin_offsetof(Relief_layering, offset) == 16U && __builtin_offsetof(Relief_layering, radius) == 24U);
