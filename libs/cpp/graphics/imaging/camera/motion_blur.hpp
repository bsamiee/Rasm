#pragma once

#include <cstdint>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/motion.h"
#include "motion_blur.h"

#pragma clang assume_nonnull begin

namespace graphics::imaging {

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto motion_choices(scheduling::Plan& plan, const motion_field& field, const imaging_motion_tiles& tiles, scheduling::Resource motion) -> scheduling::Resource {
    const auto cells = [side = tiles.tile](std::uint32_t length) { return (length + side - 1U) / side; };
    const auto grid = scheduling::plane(scheduling_format_rgba32_float, cells(tiles.width), cells(tiles.height));
    const auto extremes =
        plan.run({.function = "imaging_motion_extremes", .grid = {grid.extent[0], grid.extent[1], 1U}, .unit = scheduling_unit_simdgroups, .weight = static_cast<float>(tiles.tile * tiles.tile)},
            grid,
            {.resources = {motion}, .records = {scheduling::Record{field}, scheduling::Record{tiles}}});
    return plan.run({.function = "imaging_motion_choices"},
        scheduling::plane(scheduling_format_rgba32_float, grid.extent[0], grid.extent[1] * imaging_motion_choice_limit / 2U),
        {.resources = {extremes}, .records = {scheduling::Record{tiles}}});
}

}

#pragma clang assume_nonnull end
