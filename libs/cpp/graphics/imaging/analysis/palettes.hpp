#pragma once

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "palettes.h"

namespace graphics::imaging {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto clustered(scheduling::Plan& plan, scheduling::Resource quantities, const scheduling_resource& content, const imaging_palette& palette) -> scheduling::Resource;

}
