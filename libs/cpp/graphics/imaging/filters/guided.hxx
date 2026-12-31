#pragma once

#include <optional>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"

#include "guided.h"

namespace graphics::imaging {

// --- [TYPES] ---------------------------------------------------------------------------

struct Guided_pictures {
    scheduling::Resource picture;
    scheduling::Resource guide;
    scheduling::Resource weights;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto guided(scheduling::Plan& plan, const imaging_guided_filter& filter, const Guided_pictures& pictures, std::optional<scheduling_resource> output = {}) -> scheduling::Resource;

}
