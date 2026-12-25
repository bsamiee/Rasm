#pragma once

#include "paths.h"
#include "../shading/parameter.h"
#include "../shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { vector_level_limit = 1U << 12U };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct vector_field_view {
    metal_packed_float3x2 frame MEANING("Pixels of the field to units of the contours");
    packed_float4 channels MEANING("Weight of each channel in the value contoured");
    uint32_t level_count PARAMETER(parameter_unit_one, 0U, vector_level_limit, "Levels bound, in ascending order");
    uint32_t capacity MEANING("Pieces the buffers hold. The counter beside them ends at the number the field needs");
    float smoothness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Straight segments at 0, curves along the field's own level at 1");
} vector_field_view;

typedef struct vector_field_cell {
    uint32_t first;
    uint32_t count;
} vector_field_cell;

typedef struct vector_contour_piece {
    uint32_t cell;
    uint32_t level;
    uint16_t entry_edge;
    uint16_t exit_edge;
    uint32_t next MEANING("Piece this one runs into, none at the border of the field");
} vector_contour_piece;

static_assert(sizeof(vector_field_view) == 52U && alignof(vector_field_view) == 4U);
static_assert(sizeof(vector_field_cell) == 8U && alignof(vector_field_cell) == 4U);
static_assert(sizeof(vector_contour_piece) == 16U && alignof(vector_contour_piece) == 4U);
