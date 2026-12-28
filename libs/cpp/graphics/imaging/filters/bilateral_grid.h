#pragma once

#include "graphics/imaging/color/luminance.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Affine_grid {
    Light_weights light MEANING("Shares of the channels in the light that picks a slice");
    packed_float2 range MEANING("Light at the first and the last slice");
    packed_float2 stops MEANING("Least and greatest gain in stops");
    float strength PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the grid's color in the result");
} Affine_grid;

static_assert(sizeof(Affine_grid) == 32U && alignof(Affine_grid) == 4U);
