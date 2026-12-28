#pragma once

#include "graphics/shading/fields/lines.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Isoline_band {
    metal_isolines lines;
    uint32_t channel;
} Isoline_band;

static_assert(sizeof(Isoline_band) == 52U && alignof(Isoline_band) == 4U);
