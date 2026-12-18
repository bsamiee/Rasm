#pragma once

#include "../../shading/primitives.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Hatch_geometry {
    float turn;
    float duty;
    float phase;
    float filter_width;
} Hatch_geometry;

typedef struct Contours_parameters {
    metal_table_texture light;
    metal_table_texture above;
    metal_table_texture below;
    metal_table_texture burn;
    packed_float3 luminance;
    float step;
    float burn_stops;
    float saturation;
    float dim;
    float line_width;
    float zero_width;
    packed_float2 line_opacity;
    float hatch_pitch;
    float burn_opacity;
    Hatch_geometry hatch_geometry;
    float reference_light;
} Contours_parameters;

typedef struct Isolation_parameters {
    metal_table_texture mask;
    metal_table_texture outline;
    metal_table_texture hatch;
    packed_float3 luminance;
    float saturation;
    float dim;
    float line_width;
    float outline_opacity;
    float hatch_pitch;
    float hatch_opacity;
    float boundary;
    Hatch_geometry hatch_geometry;
} Isolation_parameters;

static_assert(sizeof(Hatch_geometry) == 16U && alignof(Hatch_geometry) == 4U);
static_assert(sizeof(Contours_parameters) == 104U && alignof(Contours_parameters) == 8U);
static_assert(sizeof(Isolation_parameters) == 80U && alignof(Isolation_parameters) == 8U);
