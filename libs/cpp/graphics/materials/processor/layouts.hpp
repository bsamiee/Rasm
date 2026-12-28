#pragma once

#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_layouts {
    uint32_t surface;
    uint32_t sample;
    uint32_t location;
} material_layouts;

static_assert(sizeof(material_layouts) == 12U && alignof(material_layouts) == 4U);
