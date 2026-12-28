#include "scaled.h"

#include <cstddef>
#include <cstdint>
#include <expected>

#include "graphics/scheduling/ordering.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/value_scale.h"

namespace graphics::charts {

namespace {

using scheduling::as_role;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto ranked(Plan& plan, Resource values, const chart_scaled& scaled, std::uint32_t count) -> Resource {
    const Record settings{chart_ranking{.count = count, .value = scaled.value, .coverage = scaled.coverage, .weight = scaled.weight, .weighted = scaled.weighted}};
    auto room = scheduling::counts(chart_rank_bins);
    room.zeroed = 1U;
    const auto counts = plan.run({.function = "chart_rank_counts", .grid = {scaled.lattice.columns, scaled.lattice.rows, 1U}}, room, {.resources = {values}, .records = {settings}});
    const auto table = as_role(chart_scaled_role_ranks, plane(scheduling_format_r32_float, count, 1U));
    return plan.run({.function = "chart_rank_values"}, table, {.resources = {summed(plan, counts, chart_rank_bins)}, .records = {settings}});
}

auto planned(const chart_scaled_drawing& drawing, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto& scaled = drawing.scaled;
    constexpr auto taps = 5.0F;
    const auto side = double{UINT16_MAX};
    const auto needs_ranks = scaled.scale.transfer == value_transfer_ranked;
    return within("scaled.lattice.columns", scaled.lattice.columns, 1.0, side)
        .and_then([&] { return within("scaled.lattice.rows", scaled.lattice.rows, 1.0, side); })
        .and_then([&] { return within("ranks", drawing.ranks, needs_ranks ? 2.0 : 0.0, chart_most_ranks); })
        .transform([&] {
            Plan plan{request, chart_scaled_role_picture};
            const auto any = plane(scheduling_format_any, request.width, request.height);
            const auto cells = plane(scheduling_format_any, scaled.lattice.columns, scaled.lattice.rows);
            const auto values = plan.supplied(chart_scaled_role_values, cells);
            const auto table = needs_ranks ? ranked(plan, values, scaled, drawing.ranks) : Resource::none;
            scheduling::Reads reads{
                .resources =
                    {values,
                        plan.supplied(chart_scaled_role_covered, any),
                        plan.supplied(chart_scaled_role_labels, any),
                        plan.supplied(chart_scaled_role_tones, any),
                        plan.supplied(chart_scaled_role_tints, cells)},
                .records = {Record{scaled}, Record{scheduling::listed(drawing.knots, drawing.knot_count)}}
            };
            reads.handles.resize(needs_ranks ? 1U : 0U, {.record = 0U, .offset = offsetof(chart_scaled, ranks), .texture = table});
            plan.run({.function = "chart_scaled_colors", .weight = taps}, as_role(chart_scaled_role_picture, any), reads);
            return plan;
        });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto chart_scaled_plan(const chart_scaled_drawing* drawing, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::charts::planned(*drawing, *request); }, storage, size, refusal);
}
