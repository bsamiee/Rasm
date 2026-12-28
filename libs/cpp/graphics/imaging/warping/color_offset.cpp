#include "color_offset.h"

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <expected>
#include <vector>

#include "data/parameters/vectors.h"
#include "graphics/imaging/camera/motion_blur.h"
#include "graphics/imaging/camera/motion_blur.hxx"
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
using scheduling::greatest_finite;
using scheduling::inside_whole;
using scheduling::least_normal;
using scheduling::Plan;
using scheduling::Reach;
using scheduling::Record;
using scheduling::Resource;
using scheduling::sized;
using scheduling::supplies;
using scheduling::texels;
using scheduling::whole_of;
using scheduling::within;
using scheduling::within_limits;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto accepted(const imaging_color_offset& offset, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    const bool moves = Plan{request, imaging_color_offset_role_shown}.holds(imaging_color_offset_role_motion);
    return every(sized(request),
        supplies(request, imaging_color_offset_role_picture, "picture"),
        within_limits(offset),
        inside_whole(offset, request),
        within("motion.span", moves ? std::abs(offset.motion.span) : 1.0F, least_normal, greatest_finite));
}

auto planned(const imaging_color_offset& offset, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return accepted(offset, request).transform([&] {
        constexpr float filter = 2.0F;
        Plan plan{request, imaging_color_offset_role_shown};
        const auto any = plan.picture(scheduling_format_any);
        const auto whole = whole_of(offset, request);
        const auto [red, green, blue] = offset.offsets;
        const packed_float2 span{std::min({red, green, blue, 0.0F}), std::max({red, green, blue, 0.0F})};
        auto tiles = imaging_motion_tiled(span, offset.limit * static_cast<float>(std::min(whole.x, whole.y)), request.width, request.height);
        tiles.origin = offset.origin;
        tiles.whole = whole;
        auto field = shading_motion_field_displacement(1.0F);
        field.confident = 0U;
        const auto radius = plan.supplied(imaging_color_offset_role_radius);
        const auto motion = plan.supplied(imaging_color_offset_role_motion, any_size(any));
        const auto share = plan.supplied(imaging_color_offset_role_share, any_size(any));
        const auto ways = plan.run({.function = "imaging_color_ways"},
            plan.picture(scheduling_format_rg16_float),
            {.resources = {radius, motion, share}, .records = {Record{offset}}, .reach = {Reach{}, offset.motion.moment == 0.0F ? around(texels(filter)) : everywhere, Reach{}}});
        const auto beside = around(texels(tiles.reach + filter));
        plan.output({.function = "imaging_color_offset_shown"},
            as_role(imaging_color_offset_role_shown, any),
            {.resources = {plan.required(imaging_color_offset_role_picture, any), ways, motion_choices(plan, field, tiles, ways), radius},
                .records = {Record{offset}, Record{field}, Record{tiles}},
                .reach = {beside, beside, around(texels(static_cast<float>(tiles.tile))), beside}});
        return plan;
    });
}

}

// --- [INTERFACE]

extern "C" auto imaging_color_offset_plan(const imaging_color_offset* offset, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*offset, *request); }, storage, size, refusal);
}

}
