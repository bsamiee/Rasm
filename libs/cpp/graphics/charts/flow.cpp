#include "flow.h"

#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"

namespace graphics::charts {

namespace {

using scheduling::as_role;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::within;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto planned(const chart_flow_drawing& drawing, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    auto flow = drawing.flow;
    const auto arrows = chart_flow_arrows_over(flow, static_cast<float>(request.width), static_cast<float>(request.height));
    const auto rows = static_cast<std::uint32_t>(arrows.y);
    flow.columns = static_cast<std::uint32_t>(arrows.x);
    const auto most = double{std::numeric_limits<float>::max()};
    return within("flow.steps", flow.steps, 1.0, chart_flow_most_steps)
        .and_then([&] { return within("flow.reference", flow.reference, double{std::numeric_limits<float>::min()}, most); })
        .and_then([&] { return within("flow.grain", flow.grain, 0.5, most); })
        .and_then([&] { return within("flow.spacing", flow.spacing, 1.0, most); })
        .transform([&] {
            Plan plan{request, chart_flow_role_streaks};
            const Record settings{flow};
            const auto vectors = plan.supplied(chart_flow_role_vectors, plane(scheduling_format_any, drawing.width, drawing.height));
            const auto tile = plane(scheduling_format_r16_float, chart_flow_tile, chart_flow_tile);
            const auto noise = plan.prepared(chart_flow_role_noise, tile, [tile, seed = flow.seed](Plan& made) {
                return made.run({.function = "chart_flow_noise"}, as_role(chart_flow_role_noise, tile), {.records = {Record{seed}}});
            });
            const auto field = plan.run({.function = "chart_flow_field"}, plane(scheduling_format_rgba16_float, drawing.width, drawing.height), {.resources = {vectors}, .records = {settings}});
            plan.run({.function = "chart_flow_streaks", .cut = scheduling_axis_flags_all, .weight = static_cast<float>(4U * flow.steps)},
                as_role(chart_flow_role_streaks, plane(scheduling_format_rgba32_float, request.width, request.height)),
                {.resources = {field, noise}, .records = {settings}});
            plan.run({.function = "chart_flow_arrows", .grid = {flow.columns, rows, 1U}},
                as_role(chart_flow_role_arrows, scheduling::buffer(std::uint64_t{flow.columns} * rows * sizeof(chart_arrow))),
                {.resources = {vectors}, .records = {settings}});
            return plan;
        });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto chart_flow_plan(const chart_flow_drawing* drawing, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::charts::planned(*drawing, *request); }, storage, size, refusal);
}
