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
#include "graphics/imaging/analysis/structure_tensor.hpp"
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

// --- [REFUSALS] ------------------------------------------------------------------------

auto carried(const imaging_hatching_work& work, std::span<const Hatch_layer> layers, bool moves) -> std::expected<void, scheduling_refusal> {
    return every(within("layer_count", work.layer_count, 0.0, hatch_most_layers),
        within("structure.deviation", work.structure.deviation, 0.0, greatest_finite),
        within("structure.faint", work.structure.faint, 0.0, greatest_finite),
        within("motion.span", moves ? std::abs(double{work.motion.span}) : 1.0, least_normal, greatest_finite))
        .and_then([&] {
            return each_row(layers, [](const Hatch_layer& layer, std::uint32_t row) static {
                return every(within("layers.spacing", layer.spacing, least_normal, greatest_finite, row), within("layers.pitch", layer.pitch, least_normal, greatest_finite, row));
            });
        });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto ruled(const imaging_hatching_work& work, const Hatch_layer& layer) -> Stripes {
    const auto& light = work.hatching.luminance;
    const float ground = layer.tool == hatch_tool_knife ? 0.0F : 1.0F;
    const float toward = 1.0F - (2.0F * ground);
    return {
        .spacing = layer.spacing,
        .pitch = layer.pitch,
        .stagger = layer.stagger,
        .angle = layer.angle,
        .hand = work.hatching.hand,
        .following = work.hatching.following,
        .crowding = layer.crowding,
        .middle = 0.5F,
        .reach = 4.0F,
        .tone = {toward * light.x, toward * light.y, toward * light.z, 0.0F},
        .ground = ground,
        .slack = work.slack,
        .interval = work.interval,
        .level = 0U
    };
}

auto planned(const imaging_hatching_work& work, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto layers = data::outcomes::borrowed(work.layers, work.layer_count);
    Plan plan{request, imaging_hatching_role_drawing};
    return carried(work, layers, plan.holds(imaging_hatching_role_motion)).transform([&] {
        const bool follows = work.hatching.following > 0.0F;
        const auto picture = plan.required(imaging_hatching_role_picture, plan.picture(scheduling_format_any));
        const auto outlines = plan.supplied(imaging_hatching_role_outlines);
        const auto motion = plan.supplied(imaging_hatching_role_motion);
        const auto shared = plan.delivered(imaging_hatching_role_form,
            form(plan,
                {{.picture = plan.supplied(imaging_hatching_role_strokes), .source = structure_source_vectors},
                    {.picture = plan.supplied(imaging_hatching_role_positions), .source = structure_source_positions},
                    {.picture = plan.supplied(imaging_hatching_role_normals)},
                    {.picture = picture}},
                plan.picture(scheduling_format_rgba16_float),
                work.structure,
                outlines));
        const auto ground = [&](std::uint32_t index, std::uint32_t place) { return index < hatch_most_grounds ? plan.supplied(imaging_hatching_role_grounds + (2U * index) + place) : Resource::none; };
        const auto solved = [&](std::uint32_t index) {
            const auto rows = ruled(work, layers[index]);
            const auto own = ground(index, 0U);
            const auto directions = own != Resource::none ? own : shared;
            const auto pairs = imaging_hatching_role_grounds + (2U * (hatch_most_grounds + index));
            const bool crowds = rows.crowding.x != 0.0F || rows.crowding.y != 0.0F;
            const Stripe_frame frame{.outlines = outlines, .motion = motion, .field = work.motion, .pairs = Stripe_pairs{.stripes = pairs, .waves = pairs + 1U}};
            return follows || crowds ? stripes(plan, rows, Stripe_grid::over(request.width, request.height, rows), follows ? directions : Resource::none, crowds ? picture : Resource::none, frame)
                                     : Solved_stripes{};
        };
        const auto fields = std::views::indices(work.layer_count) | std::views::transform(solved) | std::ranges::to<std::vector>();
        std::vector<Resource> bound(3U + (3U * hatch_most_layers), Resource::none);
        bound[0] = picture;
        bound[1] = plan.supplied(imaging_hatching_role_relief);
        bound[2U + (2U * hatch_most_layers)] = outlines;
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

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto imaging_hatching_plan(const imaging_hatching_work* work, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*work, *request); }, storage, size, refusal);
}
