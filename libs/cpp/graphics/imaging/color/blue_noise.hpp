#pragma once

#include "blue_noise.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"

namespace graphics::imaging {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto ranked_noise(scheduling::Plan& plan, const imaging_noise_mask& mask, const scheduling_resource& ranks) -> scheduling::Resource;

auto noise_values(scheduling::Plan& plan, const imaging_noise_mask& mask, scheduling::Resource ranks, const scheduling_resource& values) -> scheduling::Resource;

}
