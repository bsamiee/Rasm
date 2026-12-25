#pragma once

#include "../../shading/accumulation.h"
#include "../../shading/projections.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Froxel_history {
    metal_accumulation accumulation;
    metal_camera_parameters current;
    metal_camera_parameters previous;
    float reach MEANING("Meters from the eye to the end of the last slice");
    float growth MEANING("Exponent of distance over slices. 1 keeps them even");
} Froxel_history;

static_assert(sizeof(Froxel_history) == 340U && alignof(Froxel_history) == 4U);
