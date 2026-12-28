#pragma once

#include "graphics/reconstruction/accumulation.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/projections.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct History_parameters {
    metal_accumulation accumulation;
    metal_depth_coding depth;
} History_parameters;

typedef struct Froxel_history {
    metal_accumulation accumulation;
    metal_camera_parameters current;
    metal_camera_parameters previous;
    float reach MEANING("Meters from the eye to the end of the last slice");
    float growth MEANING("Exponent of distance over slices. 1 keeps them even");
    float previous_reach MEANING("Meters from the previous eye to the end of its last slice");
    float previous_growth MEANING("Exponent of distance over the previous slices");
} Froxel_history;

static_assert(sizeof(History_parameters) == 44U && alignof(History_parameters) == 4U);
static_assert(sizeof(Froxel_history) == 348U && alignof(Froxel_history) == 4U);
