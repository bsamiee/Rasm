#pragma once

#include <cstdint>

#include "graphics/imaging/filters/downsampling.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"

#include "lens.h"

#pragma clang assume_nonnull begin

namespace graphics::imaging {

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto prepared_opening(scheduling::Plan& plan, const imaging_lens& lens, std::uint32_t aperture, std::uint32_t opening) -> scheduling::Resource {
    auto content = scheduling::standing_whole(scheduling::plane(scheduling_format_rgba16_float, imaging_lens_opening_side, imaging_lens_opening_side));
    content.levels = most_levels(content);
    const auto hung = plan.supplied(aperture, scheduling::standing_whole(scheduling::plane(scheduling_format_any, 0U, 0U)));
    const auto drawn = [&](scheduling::Plan& made) {
        const auto finest = made.run({.function = "imaging_lens_opening", .grid = {1U, 1U, 1U}, .unit = scheduling_unit_groups, .group = {imaging_lens_opening_group, imaging_lens_opening_group, 1U}},
            level_of(content, 0U),
            {.resources = {hung}, .records = {scheduling::Record{lens.pupil.iris}, scheduling::Record{lens.glass}}, .reach = {scheduling::Reach{}}});
        return made.delivered(opening, downsampled(made, finest, content, content.levels));
    };
    return hung != scheduling::Resource::none ? drawn(plan) : imaging_lens_glass_bare(lens.glass) ? plan.supplied(opening, content) : plan.prepared(opening, content, drawn);
}

}

#pragma clang assume_nonnull end
