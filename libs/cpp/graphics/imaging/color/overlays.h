#pragma once

#include "../../shading/primitives.h"

// --- [MODELS] --------------------------------------------------------------------------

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
    float line_opacity;
    float hatch_pitch;
    float burn_opacity;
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
    uint32_t pad;
} Isolation_parameters;

static_assert(sizeof(Contours_parameters) == 80U && alignof(Contours_parameters) == 8U);
static_assert(sizeof(Isolation_parameters) == 64U && alignof(Isolation_parameters) == 8U);
