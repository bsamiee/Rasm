#pragma once

#include "graphics/imaging/filters/guided.h"
#include "graphics/shading/motion.h"
#include "graphics/shading/parameter.h"

#ifndef __METAL_VERSION__
#include "graphics/scheduling/plan.hpp"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

struct Matte_fit {
    Guide_measure guide;
    float reach MEANING("Pixels from the edge of the matte within which the picture decides, 0 to take the matte as it is");
    float window MEANING("Pixels to each side that one line from color to coverage is fitted over");
    float tolerance;
    float subject;
    float backdrop;
    uint32_t behind;
    float kept MEANING("Share of the coverage of the frame before that stays");
    float interval;
    motion_field motion;
};

struct Scene_light {
    float spill;
    float level MEANING("Mip level of the exchanged light, as wide as it reaches");
};

static_assert(sizeof(Matte_fit) == 52U + sizeof(motion_field) && sizeof(Scene_light) == 8U);

#ifndef __METAL_VERSION__
namespace graphics::imaging {

struct Matte_pictures {
    scheduling::Resource picture;
    scheduling::Resource matte;
    scheduling::Resource before{};
    scheduling::Resource motion{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto fit_coverage(scheduling::Plan& plan, Matte_fit fit, const Matte_pictures& pictures, scheduling::Resource coverage) -> void;

}
#endif
