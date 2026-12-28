#pragma once

#include "graphics/imaging/relief/domain.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Relief_weathering {
    packed_float2 drift PARAMETER(parameter_unit_one, -100.0F, 100.0F, "Slope of the mean plane downhill, 0 on a floor and (0, 1) on a wall, y down");
    packed_float2 slant PARAMETER(parameter_unit_one,
        -100.0F,
        100.0F,
        "Distance rain and falling matter cross the surface for each meter they come down to it, right and down. Faces turned toward them receive more, and one turned away nothing")
        USUAL(-2.0F, 2.0F);
    packed_float2 wind PARAMETER(parameter_unit_one, -100.0F, 100.0F, "Slope that would push loose matter and water as hard as the wind does in the open, right and down") USUAL(-1.0F, 1.0F);
    float scale PARAMETER(
        parameter_unit_meter, 0.0F, 1.0F, "Size of the finest relief that steers water and loose matter, near 2.7 mm for a film of water that levels what is finer, 0 for every texel")
        USUAL(0.001F, 0.01F);
    uint32_t steps PARAMETER(parameter_unit_one, 0, relief_side, "Texels water travels at each level of detail, 0 for a sixteenth of the shorter side") USUAL(16, 256);
    float wake PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Slope of the line from the top of an obstacle to where the wind behind it starts to return, 0 for none behind any") USUAL(0.06F, 0.15F);
    float rain PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Depth of water gained per meter of travel") USUAL(0.0001F, 0.01F);
    float evaporation PARAMETER(parameter_unit_per_meter, 0.0F, 1.0e6F, "Share of water lost per meter of travel") USUAL(0.0F, 10.0F);
    float fall PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Depth of loose matter gained per meter of travel") USUAL(0.0F, 0.01F);
    float repose PARAMETER(parameter_unit_one, 0.0F, 1.0e6F, "Slope at which loose matter comes to rest") USUAL(0.4F, 0.8F);
    float strength PARAMETER(parameter_unit_one, 0.0F, 1.0e6F, "Slope past which bare bed crumbles") USUAL(0.8F, 3.0F);
    float mobility PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the stable step taken") USUAL(0.5F, 1.0F);
    float capacity PARAMETER(parameter_unit_one, 0.0F, 1.0e6F, "Matter that a depth of water moving down a unit slope can hold, as a depth") USUAL(0.5F, 10.0F);
    float abrasion PARAMETER(parameter_unit_per_meter, 0.0F, 1.0e6F, "Share of missing load picked up per meter of travel") USUAL(1.0F, 50.0F);
    float settling PARAMETER(parameter_unit_per_meter, 0.0F, 1.0e6F, "Share of excess load dropped per meter of travel") USUAL(5.0F, 100.0F);
} Relief_weathering;

static_assert(sizeof(Relief_weathering) == 72U && alignof(Relief_weathering) == 4U);
static_assert(__builtin_offsetof(Relief_weathering, wake) == 32U && __builtin_offsetof(Relief_weathering, settling) == 68U);
