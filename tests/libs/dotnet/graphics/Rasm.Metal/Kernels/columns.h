#pragma once

#include "graphics/shading/parameter.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct column_sums_parameters {
    metal_table_texture weights;
    float gain;
    float lift;
} column_sums_parameters;

typedef struct column_gains_parameters {
    float gain;
} column_gains_parameters;

typedef struct color_volume_parameters {
    packed_float4 origin;
} color_volume_parameters;

typedef struct volume_slice_parameters {
    metal_table_texture_3d volume;
    uint32_t depth;
    uint32_t reserved;
} volume_slice_parameters;

typedef struct color_rotation_parameters {
    float gain;
} color_rotation_parameters;

static_assert(sizeof(column_sums_parameters) == 16U && alignof(column_sums_parameters) == 8U);
static_assert(sizeof(volume_slice_parameters) == 16U && alignof(volume_slice_parameters) == 8U);
