#include "color_offset.h"

#include <algorithm>
#include <cstddef>
#include <expected>

#include "data/parameters/vectors.h"
#include "graphics/imaging/camera/motion_blur.h"
#include "graphics/imaging/motion.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/kernel.h"
#include "graphics/shading/motion.h"

namespace graphics::imaging {

namespace {

using scheduling::any_size;
using scheduling::around;
using scheduling::as_role;
using scheduling::every;
using scheduling::everywhere;
using scheduling::includes;
using scheduling::inside_whole;
using scheduling::Plan;
using scheduling::Reach;
using scheduling::Record;
using scheduling::sized;
using scheduling::supplies;
using scheduling::texels;
using scheduling::within_limits;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto accepted(const imaging_color_offset& offset, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    const bool moves = includes(request.held, imaging_color_offset_role_motion);
    return every(sized(request), supplies(request, imaging_color_offset_role_picture, "picture"), within_limits(offset), inside_whole(offset, request), motion_span(offset.motion, moves));
}

auto planned(const imaging_color_offset& offset, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return accepted(offset, request).transform([&] {
        constexpr float filter = 2.0F;
        Plan plan{request, imaging_color_offset_role_shown};
        const auto any = plan.picture(scheduling_format_any);
        const auto [red, green, blue] = offset.offsets;
        const packed_float2 span{std::min({red, green, blue, 0.0F}), std::max({red, green, blue, 0.0F})};
        const auto tiles = motion_tiles(offset, request, span, offset.limit);
        auto field = shading_motion_field_displacement(1.0F);
        field.confident = 0U;
        const auto radius = plan.supplied(imaging_color_offset_role_radius);
        const auto motion = plan.supplied(imaging_color_offset_role_motion, any_size(any));
        const auto share = plan.supplied(imaging_color_offset_role_share, any_size(any));
        const auto ways = plan.run({.function = "imaging_color_ways"},
            plan.picture(scheduling_format_rg16_float),
            {.resources = {radius, motion, share}, .records = {Record{offset}}, .reach = {Reach{}, offset.motion.moment == 0.0F ? around(texels(filter)) : everywhere, Reach{}}});
        plan.output({.function = "imaging_color_offset_shown"},
            as_role(imaging_color_offset_role_shown, any),
            {.resources = {plan.required(imaging_color_offset_role_picture, any), ways, motion_choices(plan, field, tiles, ways), radius},
                .records = {Record{offset}, Record{field}, Record{tiles}},
                .reach = motion_reach(tiles)});
        return plan;
    });
}

}

// --- [INTERFACE]

extern "C" auto imaging_color_offset_plan(const imaging_color_offset* offset, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*offset, *request); }, storage, size, refusal);
}

}
