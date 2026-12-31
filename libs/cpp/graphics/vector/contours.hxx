#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/primitives.h"

#include "contours.h"

#ifndef __METAL_VERSION__
#include <cstdint>
#endif

// --- [VALUES] --------------------------------------------------------------------------

CONSTANT int32_t cell_edges = 4;
CONSTANT uint32_t cell_most_levels = 2U * vector_level_limit;

// --- [TYPES] ---------------------------------------------------------------------------

struct Field_view {
    packed_float3x2 frame;
    packed_float4 channels;
    float period;
    float smoothness;
    uint32_t level_count;
    int32_t mirror MEANING("Sum of the levels at or under a value and those under its negative, for levels that mirror about 0");
};

struct Contour_mark {
    uint32_t level;
    uint32_t seed;
};

static_assert(sizeof(Field_view) == 56U && sizeof(Contour_mark) == 8U);
