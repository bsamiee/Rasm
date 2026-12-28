#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifndef __METAL_VERSION__
#include <stdint.h>
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { vector_cell_levels = 1U << 13U };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct vector_field_view {
    metal_packed_float3x2 frame;
    packed_float4 channels;
    float period;
    float smoothness;
    uint32_t level_count;
    int32_t mirror MEANING("Sum of the levels at or under a value and those under its negative, for levels that mirror about 0");
    uint32_t capacity;
} vector_field_view;

typedef struct vector_contour_mark {
    uint32_t level;
    uint32_t seed;
} vector_contour_mark;

typedef struct vector_contour_room {
    uint32_t held MEANING("Curves traced, 0 where they have no room");
    uint32_t needed;
} vector_contour_room;

static_assert(sizeof(vector_field_view) == 60U && sizeof(vector_contour_mark) == 8U && sizeof(vector_contour_room) == 8U);
