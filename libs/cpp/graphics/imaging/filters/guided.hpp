#pragma once

#include "graphics/scheduling/plan.hpp"
#include "guided.h"

namespace graphics::imaging {

// --- [TYPES] ---------------------------------------------------------------------------

struct Guided_pictures {
    scheduling::Resource picture;
    scheduling::Resource guide;
    scheduling::Resource weights;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto guided_sums(scheduling::Plan& plan, const imaging_guided_filter& filter, const Guided_pictures& pictures) -> scheduling::Resource;

}
