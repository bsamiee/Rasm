#pragma once

#include <cstdint>
#include <expected>

#include "burn.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"

namespace graphics::imaging {

// --- [TYPES] ---------------------------------------------------------------------------

struct Burning_film {
    scheduling::Resource film;
    scheduling::Resource table;
    bool pictured{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto accepted(const Imaging_film_burning& burning) -> std::expected<void, scheduling_refusal>;

auto burned(scheduling::Plan& plan, const Imaging_film_burning& burning, const scheduling_resource& output, const Burning_film& film, std::uint32_t pair) -> scheduling::Resource;

}
