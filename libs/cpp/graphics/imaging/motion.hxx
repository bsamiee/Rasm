#pragma once

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <vector>

#include "data/parameters/vectors.h"
#include "graphics/imaging/camera/motion_blur.h"
#include "graphics/scheduling/limits.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/motion.h"

#pragma clang assume_nonnull begin

namespace graphics::imaging {

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto motion_span(const shading_motion_field& field, bool used, scheduling::Control_name name = "motion.span", std::uint32_t row = 0U) {
    return scheduling::within(name, used ? std::abs(double{field.span}) : 1.0, scheduling::least_normal, scheduling::greatest_finite, row);
}

auto motion_tiles(const auto& scene, const scheduling_request& request, packed_float2 span, float reach) -> imaging_motion_tiles {
    const auto whole = scheduling::whole_of(scene, request);
    auto tiles = imaging_motion_tiled(span, reach * static_cast<float>(std::min(whole.x, whole.y)), request.width, request.height);
    tiles.origin = scene.origin;
    tiles.whole = whole;
    return tiles;
}

inline auto motion_reach(const imaging_motion_tiles& tiles, float away = 0.0F) -> std::vector<scheduling::Reach> {
    constexpr float filter = 2.0F;
    const auto followed = scheduling::around(scheduling::texels(away + tiles.reach + filter));
    return {followed, followed, scheduling::around(scheduling::texels(away + static_cast<float>(tiles.tile))), followed};
}

inline auto motion_choices(scheduling::Plan& plan, const shading_motion_field& field, const imaging_motion_tiles& tiles, scheduling::Resource motion) -> scheduling::Resource {
    const auto cells = [side = tiles.tile](std::uint32_t first, std::uint32_t length) { return (first % side + length + side - 1U) / side; };
    const auto grid = scheduling::plane(scheduling_format_rgba32_float, cells(tiles.origin.x, tiles.width), cells(tiles.origin.y, tiles.height));
    const auto side = static_cast<float>(tiles.tile);
    const auto extremes =
        plan.run({.function = "imaging_motion_extremes", .grid = {grid.extent[0], grid.extent[1], 1U}, .unit = scheduling_unit_simdgroups, .weight = static_cast<float>(tiles.tile * tiles.tile)},
            grid,
            {.resources = {motion}, .records = {scheduling::Record{field}, scheduling::Record{tiles}}, .reach = {scheduling::around(scheduling::texels(side))}});
    return plan.run({.function = "imaging_motion_choices", .grid = {grid.extent[0], grid.extent[1], 1U}, .cut = scheduling_axis_flags_all},
        scheduling::plane(scheduling_format_rgba32_float, grid.extent[0], grid.extent[1] * imaging_motion_choice_limit / 2U),
        {.resources = {extremes}, .records = {scheduling::Record{tiles}}, .reach = {scheduling::around(scheduling::texels(tiles.reach + 2.0F * side))}});
}

}

#pragma clang assume_nonnull end
