#pragma once

#include "graphics/scheduling/plan.hxx"

#include "foreground.h"

namespace graphics::imaging {

// --- [TYPES] ---------------------------------------------------------------------------

struct Matte_pictures {
    scheduling::Resource picture{};
    scheduling::Resource matte{};
    scheduling::Resource before{};
    scheduling::Resource motion{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto fit_coverage(scheduling::Plan& plan, const imaging_foreground& settings, float reach, float window, const Matte_pictures& pictures, scheduling::Resource coverage) -> void;

}
