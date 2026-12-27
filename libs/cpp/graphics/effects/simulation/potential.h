#pragma once

#include "domain.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct potential_problem {
    packed_float4 load PARAMETER("1/m2", -__FLT_MAX__, __FLT_MAX__, "Curvature asked of each channel everywhere. A negative one raises a dome");
    float pitch PARAMETER("m", 0.0F, __FLT_MAX__, "Side of a pixel. 1 states every length in pixels");
    float screening PARAMETER("1/m2", 0.0F, __FLT_MAX__, "Pull toward the held picture inside the mask, one over the square of the distance over which a change fades");
    simulation_side edge MEANING("Closed lets nothing cross the border, open holds it at the held picture, periodic repeats");
    uint32_t channels PARAMETER("1", 1, 4, "Channels solved, each by itself");
} potential_problem;

typedef struct potential_step {
    potential_problem problem;
    uint32_t width;
    uint32_t height;
    uint32_t channel;
} potential_step;

static_assert(sizeof(potential_problem) == 32U && alignof(potential_problem) == 4U);
static_assert(sizeof(potential_step) == 44U && alignof(potential_step) == 4U);
