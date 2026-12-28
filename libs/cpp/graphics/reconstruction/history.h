#pragma once

#include "accumulation.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/motion.h"
#include "graphics/shading/parameter.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct History_filter {
    metal_accumulation accumulation MEANING("Settings the history was gathered with. Its certainty tells noise from a difference in light");
    float settled MEANING("Samples after which a pixel keeps its own light") USUAL(8.0F, 64.0F);
    uint32_t stride MEANING("Texels between the pixel and its neighbors, doubled for each pass");
} History_filter;

typedef struct History_parameters {
    metal_accumulation accumulation;
    metal_depth_coding depth;
    motion_field motion MEANING("How the motion picture is stored. Vectors that lead back end at the previous frame, and a velocity is followed over the interval");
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

static_assert(sizeof(History_filter) == 40U && alignof(History_filter) == 4U);
static_assert(sizeof(History_parameters) == 80U && alignof(History_parameters) == 4U);
static_assert(sizeof(Froxel_history) == 352U && alignof(Froxel_history) == 4U);
