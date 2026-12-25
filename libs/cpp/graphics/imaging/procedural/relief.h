#pragma once

#include "../../shading/hash.h"
#include "../../shading/noise.h"
#include "../../shading/parameter.h"
#include "../../shading/primitives.h"
#include "../../shading/sampling.h"
#include "../../shading/scatter.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Glass_texture {
    metal_seed_parameters seed;
    float cell MEANING("Width of a cell in short sides");
    float edge PARAMETER(parameter_unit_one, 0.5F, 32.0F, "Power by which a cell falls toward its sides, 2 for round shoulders, more for a flat top");
    float corners PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Height left in the corners, 0 for round cells and 1 for square ones");
    float dome PARAMETER(parameter_unit_one, 0.1F, 8.0F, "Power on the height, one half for a lens");
    float woven PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share in which every other cell sinks as far as its neighbor rises");
    float mean PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Mean height of a cell, which a pixel wider than it sees");
    float pressed PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the cells in the height, 0 for plain glass");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the noise in it");
    metal_octaves_parameters octaves;
} Glass_texture;

typedef struct Surface_raindrops_parameters {
    metal_scatter_parameters elements;
    float variation;
    float softness;
    float lens;
    float trails;
    float direction;
    float length;
} Surface_raindrops_parameters;

static_assert(sizeof(Glass_texture) == 56U && alignof(Glass_texture) == 4U);
static_assert(sizeof(Surface_raindrops_parameters) == 328U && alignof(Surface_raindrops_parameters) == 8U);
