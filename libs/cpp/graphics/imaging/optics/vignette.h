#pragma once

#include "graphics/shading/fields.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/projections.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Pull_illumination_parameters {
    rasm_metal_table_texture color;
    rasm_metal_projection_parameters lens;
    float alpha;
} Pull_illumination_parameters;

typedef struct Pull_coverage_parameters {
    rasm_metal_table_texture color;
    rasm_metal_field_program_parameters program;
    float alpha;
    float band;
} Pull_coverage_parameters;
