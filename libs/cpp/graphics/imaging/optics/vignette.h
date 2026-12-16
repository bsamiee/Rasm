#pragma once

#include "../../shading/fields.h"
#include "../../shading/primitives.h"
#include "../../shading/projections.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Pull_illumination_parameters {
    metal_table_texture color;
    metal_projection_parameters lens;
    float alpha;
} Pull_illumination_parameters;

typedef struct Pull_coverage_parameters {
    metal_table_texture color;
    metal_field_program_parameters program;
    float alpha;
    float band;
} Pull_coverage_parameters;

static_assert(sizeof(Pull_illumination_parameters) == 104U && alignof(Pull_illumination_parameters) == 8U);
static_assert(sizeof(Pull_coverage_parameters) == 24U && alignof(Pull_coverage_parameters) == 8U);
static_assert(__builtin_offsetof(Pull_illumination_parameters, lens) == 8U && __builtin_offsetof(Pull_illumination_parameters, alpha) == 96U);
static_assert(__builtin_offsetof(Pull_coverage_parameters, program) == 8U && __builtin_offsetof(Pull_coverage_parameters, alpha) == 16U);
