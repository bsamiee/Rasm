#pragma once

#include <cstddef>
#include <expected>

#include "data/outcomes/borrowed.hxx"
#include "graphics/simulation/fields.hxx"

#include "liquid.h"

namespace graphics::simulation {

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto liquid_sources(const simulation_liquid_step& step) -> std::expected<Rows, field_lowered> {
    return followed(
        Rows{}, step.follows, offsetof(simulation_liquid_scene, sources) + 1U, data::outcomes::borrowed(step.sources), {.time = double{step.frame.time}, .interval = double{step.frame.interval}});
}

}
