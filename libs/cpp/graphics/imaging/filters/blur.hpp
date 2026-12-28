#pragma once

#include "blur.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct imaging_blur_pass {
    packed_float2 extent MEANING("Points the whole picture spans");
    uint32_t reads;
    imaging_blur_edge edge;
    float steadiness MEANING("As in the blur for the pass that ends it, 0 for one before");
    float highlights MEANING("As in the blur for the pass that ends it, 0 for one before");
    shading_color_primaries primaries;
    uint16_t reserved;
};

static_assert(sizeof(imaging_blur_pass) == 28U && alignof(imaging_blur_pass) == 4U);
