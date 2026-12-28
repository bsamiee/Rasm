#pragma once

#include <cmath>
#include <cstdint>

#include "graphics/scheduling/plan.hpp"
#include "morphology.h"

#pragma clang assume_nonnull begin

namespace graphics::imaging {

// --- [TYPES] ---------------------------------------------------------------------------

struct Window {
    float across;
    float down;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto extremum_along(scheduling::Plan& plan, scheduling::Resource picture, const scheduling_resource& content, const Extremum& line) -> scheduling::Resource {
    const auto swept = [&] {
        const auto width = content.extent[0];
        const auto height = content.extent[1];
        const bool level = line.down == 0;
        auto runs = content;
        runs.kind = scheduling_resource_kind_planes;
        runs.extent[2] = 2U;
        const scheduling::Record record{line};
        const auto held = plan.run(
            {.function = "imaging_extremum_runs", .grid = {level ? 1U : width, level ? height : 1U, 2U}, .cut = scheduling_axis_flags_all, .weight = static_cast<float>(level ? width : height)},
            runs,
            {.resources = {picture}, .records = {record}});
        return plan.run({.function = "imaging_extremum"}, content, {.resources = {picture, held}, .records = {record}});
    };
    return std::abs(line.radius) > 0.0F ? swept() : picture;
}

inline auto extremum_within(scheduling::Plan& plan, scheduling::Resource picture, const scheduling_resource& content, const Window& window) -> scheduling::Resource {
    const auto rows = extremum_along(plan, picture, content, {.radius = window.across, .across = 1, .down = 0});
    return extremum_along(plan, rows, content, {.radius = window.down, .across = 0, .down = 1});
}

}

#pragma clang assume_nonnull end
