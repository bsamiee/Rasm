#pragma once

#include <cstdint>

#include "aperture.h"
#include "graphics/imaging/filters/downsampling.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "lens.h"

#pragma clang assume_nonnull begin

namespace graphics::imaging {

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto opened(metal_iris_parameters iris) -> metal_iris_parameters {
    iris.circumradius = iris.circumradius > 0.0F ? iris.circumradius : imaging_iris_circumradius(iris.blades, iris.roundness);
    return iris;
}

inline auto prepared_opening(scheduling::Plan& plan, const metal_iris_parameters& iris, const Lens_glass& glass, std::uint32_t aperture, std::uint32_t opening) -> scheduling::Resource {
    auto content = scheduling::standing_whole(scheduling::plane(scheduling_format_rgba16_float, lens_opening_side, lens_opening_side));
    content.levels = most_levels(content);
    const auto hung = plan.supplied(aperture, scheduling::standing_whole(scheduling::plane(scheduling_format_any, 0U, 0U)));
    const auto drawn = [&](scheduling::Plan& made, scheduling::Resource shape) {
        const auto finest = made.scratch(level_of(content, 0U));
        made.update({.function = "imaging_lens_opening", .grid = {1U, 1U, 1U}, .unit = scheduling_unit_groups, .group = {lens_opening_group, lens_opening_group, 1U}},
            finest,
            {.resources = {shape}, .records = {scheduling::Record{iris}, scheduling::Record{glass}}, .reach = {scheduling::Reach{}}},
            scheduling_access_written);
        return made.delivered(opening, downsampled(made, finest, content, content.levels));
    };
    return hung != scheduling::Resource::none ? drawn(plan, hung)
           : lens_glass_clear(glass)          ? plan.supplied(opening, content)
                                              : plan.prepared(opening, content, [&](scheduling::Plan& made) { return drawn(made, scheduling::Resource::none); });
}

}

#pragma clang assume_nonnull end
