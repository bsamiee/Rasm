#pragma once

#include "graphics/shading/fields/lines.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Surface_print {
    metal_surface_marks marks;
    metal_surface_mark_code mark;
    packed_float3 luminance;
    uint32_t has_normals;
} Surface_print;

typedef struct Isoline_band {
    metal_isolines lines;
    uint32_t channel;
} Isoline_band;

static_assert(sizeof(Surface_print) == 96U && alignof(Surface_print) == 4U);
static_assert(sizeof(Isoline_band) == 52U && alignof(Isoline_band) == 4U);
