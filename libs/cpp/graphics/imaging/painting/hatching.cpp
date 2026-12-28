#include "hatching.h"

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "graphics/imaging/analysis/stripes.h"
#include "graphics/imaging/analysis/stripes.hpp"
#include "graphics/imaging/analysis/structure_tensor.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::each_row;
using scheduling::every;
using scheduling::greatest_finite;
using scheduling::least_normal;
using scheduling::Plan;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto carried(const imaging_hatching_work& work, std::span<const Hatch_layer> layers, bool moves) -> std::expected<void, scheduling_refusal> {
    const auto& course = work.hatching.course;
    return every(within("layer_count", work.layer_count, 0.0, hatch_most_layers),
        within("hatching.course.smoothing", course.smoothing, 0.0, 1.0),
        within("hatching.course.faint", course.faint, 0.0, greatest_finite),
        within("hatching.course.motion.span", moves ? std::abs(double{course.motion.span}) : 1.0, least_normal, greatest_finite))
        .and_then([&] {
            return each_row(layers, [](const Hatch_layer& layer, std::uint32_t row) static {
                return every(within("layers.spacing", layer.spacing, least_normal, greatest_finite, row), within("layers.pitch", layer.pitch, least_normal, greatest_finite, row));
            });
        });
}

auto ruled(const Hatching& hatching, const Hatch_layer& layer) -> Stripes {
    const auto& light = hatching.luminance;
    const float ground = layer.tool == hatch_tool_knife ? 0.0F : 1.0F;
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
        .course = hatching.course,
        .level = 0U
    };
}

auto planned(const imaging_hatching_work& work, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto layers = data::outcomes::borrowed(work.layers, work.layer_count);
    Plan plan{request, imaging_hatching_role_drawing};
    return carried(work, layers, plan.holds(std::uint32_t{imaging_hatching_role_guides} + imaging_guide_motion)).transform([&] {
        const auto picture = plan.required(imaging_hatching_role_picture, plan.picture(scheduling_format_any));
        const auto rows = layers | std::views::transform([&](const Hatch_layer& layer) { return ruled(work.hatching, layer); }) | std::ranges::to<std::vector>();
        const auto shared = rows.empty() ? Rows_lead{} : led(plan, rows.front(), imaging_hatching_role_guides, picture, request.width, request.height);
        const auto ground = [&](std::uint32_t index, std::uint32_t place) { return plan.supplied(imaging_hatching_role_grounds + (2U * index) + place); };
        const auto solved = [&](std::uint32_t index) {
            const auto& own = rows[index];
            const bool follows = own.course.following > 0.0F;
            const bool crowds = own.crowding.x != 0.0F || own.crowding.y != 0.0F;
            const auto form = follows ? ground(index, 0U) : Resource::none;
            const Rows_lead lead{.directions = form != Resource::none ? form : shared.directions, .outlines = shared.outlines, .contours = shared.contours, .motion = shared.motion};
            const Stripe_pairs kept{.first = 2U * index, .stripes = imaging_hatching_role_rows, .waves = imaging_hatching_role_rows};
            return follows || crowds ? stripes(plan, own, Stripe_grid::over(request.width, request.height, own), lead, crowds ? picture : Resource::none, kept) : Solved_stripes{};
        };
        const auto fields = std::views::indices(work.layer_count) | std::views::transform(solved) | std::ranges::to<std::vector>();
        std::vector<Resource> bound(3U + (3U * hatch_most_layers), Resource::none);
        bound[0] = picture;
        bound[1] = plan.supplied(imaging_hatching_role_relief);
        bound[2U + (2U * hatch_most_layers)] = shared.outlines;
        std::ranges::for_each(std::views::indices(work.layer_count), [&](std::uint32_t index) {
            bound[2U + index] = fields[index].stripes;
            bound[2U + hatch_most_layers + index] = fields[index].waves;
            bound[3U + (2U * hatch_most_layers) + index] = ground(index, 1U);
        });
        auto record = work.hatching;
        record.layers = work.layer_count;
        plan.output({.function = "imaging_hatching"},
            as_role(imaging_hatching_role_drawing, plan.picture(scheduling_format_any)),
            {.resources = std::move(bound), .records = {Record{record}, Record{layers}}});
        return std::move(plan);
    });
}

}

// --- [INTERFACE]

extern "C" auto imaging_hatching_plan(const imaging_hatching_work* work, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*work, *request); }, storage, size, refusal);
}

}
