#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifndef __METAL_VERSION__
#include <stdint.h>
#endif

// --- [TYPES] ---------------------------------------------------------------------------

struct Field_view {
    metal_packed_float3x2 frame;
    packed_float4 channels;
    float period;
    float smoothness;
    uint32_t level_count;
    int32_t mirror MEANING("Sum of the levels at or under a value and those under its negative, for levels that mirror about 0");
    uint32_t capacity;
};

struct Contour_mark {
    uint32_t level;
    uint32_t seed;
};

struct Contour_room {
    uint32_t held MEANING("Curves traced, 0 where they have no room");
    uint32_t needed;
};

static_assert(sizeof(Field_view) == 60U && sizeof(Contour_mark) == 8U && sizeof(Contour_room) == 8U);
