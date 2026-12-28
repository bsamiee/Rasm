#pragma once

#include "foreground.h"
#include "graphics/scheduling/plan.hpp"

namespace graphics::imaging {

// --- [TYPES] ---------------------------------------------------------------------------

struct Matte_pictures {
    scheduling::Resource picture{};
    scheduling::Resource matte{};
    scheduling::Resource before{};
    scheduling::Resource motion{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto fit_coverage(scheduling::Plan& plan, const imaging_foreground& settings, float reaches, const Matte_pictures& pictures, scheduling::Resource coverage) -> void;

}
