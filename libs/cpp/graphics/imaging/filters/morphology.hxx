#pragma once

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"

namespace graphics::imaging {

// --- [TYPES] ---------------------------------------------------------------------------

struct Window {
    float across;
    float down;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto extremum_within(scheduling::Plan& plan, scheduling::Resource picture, const scheduling_resource& content, const Window& window, const scheduling_resource& output) -> scheduling::Resource;

inline auto extremum_within(scheduling::Plan& plan, scheduling::Resource picture, const scheduling_resource& content, const Window& window) -> scheduling::Resource {
    return extremum_within(plan, picture, content, window, content);
}

}
