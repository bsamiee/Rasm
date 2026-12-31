#pragma once

#include "data/parameters/parameter.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct studio_grain {
    float size PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Size of a grain") USUAL(0.0001F, 0.001F);
} studio_grain;
