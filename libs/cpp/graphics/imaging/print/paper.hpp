#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "sheet_light.h"

#ifndef __METAL_VERSION__
#include <cstdint>

namespace graphics::imaging {

#endif

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t {
    rip_table_steps = 256U,
    rip_table_run = 16U,
    rip_table_runs = rip_table_steps / rip_table_run,
    rip_table_width MEANING("Points of the path, then the circle around each run of them, then the length of the whole, the side torn away and whether it starts inside the sheet") = rip_table_steps
        + rip_table_runs + 1U
};

// --- [TYPES] ---------------------------------------------------------------------------

struct Sheet_lighting {
    Sheet_light light;
    packed_float2 center MEANING("Place on the sheet in the middle of the view, meters");
    float texel_size;
    float highest MEANING("Height of the tallest flap, fold or raised ink over the sheet around it, for which shadows are sought. 0 for none");
    packed_float2 around MEANING("Place in the middle of the coarser form around the view");
    float around_texel;
};

static_assert(sizeof(Sheet_lighting) == sizeof(Sheet_light) + 28U && alignof(Sheet_lighting) == 4U);

#ifndef __METAL_VERSION__

}

#endif
