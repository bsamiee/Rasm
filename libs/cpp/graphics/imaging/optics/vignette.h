#pragma once

#include "../../shading/fields.h"
#include "../../shading/primitives.h"
#include "../../shading/projections.h"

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

static_assert(sizeof(Pull_illumination_parameters) == 104U && alignof(Pull_illumination_parameters) == 8U);
static_assert(sizeof(Pull_coverage_parameters) == 24U && alignof(Pull_coverage_parameters) == 8U);
