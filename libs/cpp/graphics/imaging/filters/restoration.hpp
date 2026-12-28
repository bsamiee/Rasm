#pragma once

#include <cstdint>
#include <vector>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "restoration.h"

namespace graphics::imaging {

// --- [TYPES] ---------------------------------------------------------------------------

struct Noise_seen {
    std::vector<scheduling_resource> contents;
    std::vector<scheduling::Resource> levels;
    scheduling::Resource profile;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto noise_seen(scheduling::Plan& plan, const imaging_noise& settings, scheduling::Resource picture, std::uint32_t profile) -> Noise_seen;

}
