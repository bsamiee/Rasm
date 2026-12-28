#pragma once

#include "graphics/shading/parameter.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { warp_most_strokes = 65536 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Warp_brushwork {
    uint32_t width MEANING("Pixels of the picture the plane lies over");
    uint32_t height;
    uint32_t count PARAMETER(parameter_unit_one, 0, warp_most_strokes, "Strokes laid over the plane, the oldest first");
    float kept PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the plane that stays under the strokes, 0 to begin again");
} Warp_brushwork;

static_assert(sizeof(Warp_brushwork) == 16U && alignof(Warp_brushwork) == 4U);
