#include "hatching.h"

#include <algorithm>
#include <cstdint>
#include <expected>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "graphics/imaging/analysis/stripes.h"
#include "graphics/imaging/analysis/stripes.hxx"
#include "graphics/imaging/analysis/structure_tensor.h"
#include "graphics/imaging/motion.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::each_row;
using scheduling::entry_within_limits;
using scheduling::every;
using scheduling::Plan;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;
using scheduling::within_limits;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto carried(const imaging_hatching_work& work, std::span<const imaging_hatch_layer> layers, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    const auto& course = work.hatching.course;
    return every(scheduling::sized(request),
        scheduling::counted("layer_count", work.layer_count, work.layers != nullptr, imaging_hatch_most_layers),
        within("relief", work.hatching.relief, imaging_hatch_relief_none, imaging_hatch_relief_normal),
        within_limits(work, course, work.hatching.toning, work.hatching.bend),
        motion_span(course.motion, scheduling::includes(request.held, std::uint32_t{imaging_hatching_role_guides} + imaging_guide_motion), "hatching.course.motion.span"))
        .and_then([&] {
            return each_row(layers, [](const imaging_hatch_layer& layer, std::uint32_t row) static {
                const auto checked = [&](const auto&... fields) { return entry_within_limits<&imaging_hatching_work::layers>(layer, row, fields...); };
                return every(within("layers.tool", layer.tool, imaging_hatch_tool_pen, imaging_hatch_tool_knife, row),
                    checked(layer.marks, layer.spacing, layer.pitch, layer.stagger, layer.angle, layer.crowding, layer.phase, layer.counted, layer.tremor, layer.patch, layer.turning, layer.wander),
                    layer.tremor > 0.0F ? checked(layer.tremor_length) : std::expected<void, scheduling_refusal>{},
                    layer.wander > 0.0F ? checked(layer.wander_length) : std::expected<void, scheduling_refusal>{});
            });
        });
}

auto ruled(const imaging_hatching& hatching, const imaging_hatch_layer& layer) -> imaging_stripes {
    const auto& light = hatching.luminance;
    const auto ground = static_cast<float>(layer.tool == imaging_hatch_tool_pen);
    const float toward = 1.0F - (2.0F * ground);
    return {
        .spacing = layer.spacing,
        .pitch = layer.pitch,
        .stagger = layer.stagger,
        .angle = layer.angle,
        .crowding = layer.crowding,
        .middle = 0.5F,
        .reach = 4.0F,
        .tone = {toward * light.x, toward * light.y, toward * light.z, 0.0F},
        .ground = ground,
        .course = hatching.course
    };
}

auto planned(const imaging_hatching_work& work, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto layers = data::outcomes::borrowed(work.layers, work.layer_count);
    Plan plan{request, imaging_hatching_role_drawing};
    return carried(work, layers, request).transform([&] {
        const auto picture = plan.required(imaging_hatching_role_picture, plan.picture());
        const bool follows = work.hatching.course.following > 0.0F;
        const auto shared = layers.empty() ? Rows_lead{} : led(plan, ruled(work.hatching, layers.front()), imaging_hatching_role_guides, picture, request.width, request.height);
        const auto map = scheduling::plane(scheduling_format_any, 0U, 0U);
        const auto ground = [&](std::uint32_t index, std::uint32_t place) { return plan.supplied(imaging_hatching_role_grounds + (2U * index) + place, map); };
        std::vector<Resource> bound(3U + (3U * imaging_hatch_most_layers), Resource::none);
        bound[0] = picture;
        bound[1] = plan.supplied(imaging_hatching_role_relief, map);
        bound[2U + (2U * imaging_hatch_most_layers)] = shared.outlines;
        std::ranges::for_each(std::views::indices(work.layer_count), [&](std::uint32_t index) {
            const auto own = ruled(work.hatching, layers[index]);
            const bool crowds = own.crowding.x != 0.0F || own.crowding.y != 0.0F;
            const auto form = follows ? ground(index, 0U) : Resource::none;
            const Rows_lead lead{.directions = form != Resource::none ? form : shared.directions, .outlines = shared.outlines, .contours = shared.contours, .motion = shared.motion};
            const Stripe_pairs kept{.first = 2U * index, .stripes = imaging_hatching_role_rows, .waves = imaging_hatching_role_rows};
            const auto solved = layers[index].patch > 0.0F ? Solved_stripes{.waves = lead.directions}
                                : follows || crowds        ? stripes(plan, own, Stripe_grid::over(request.width, request.height, own), lead, crowds ? picture : Resource::none, kept)
                                                           : Solved_stripes{};
            bound[2U + index] = solved.stripes;
            bound[2U + imaging_hatch_most_layers + index] = solved.waves;
            bound[3U + (2U * imaging_hatch_most_layers) + index] = ground(index, 1U);
        });
        auto record = work.hatching;
        record.layers = work.layer_count;
        plan.output({.function = "imaging_hatching_picture"}, as_role(imaging_hatching_role_drawing, plan.picture()), {.resources = std::move(bound), .records = {Record{record}, Record{layers}}});
        return std::move(plan);
    });
}

}

SCHEDULING_PLAN(imaging_hatching, imaging_hatching_work, work)

}
