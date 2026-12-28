#include "edges.h"

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <ranges>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::every;
using scheduling::greatest_finite;
using scheduling::Plan;
using scheduling::Reach;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto planned(const imaging_edge_trace& trace, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return every(within("deviation", trace.deviation, 0.5, 64.0),
        within("low", trace.low, 0.0, greatest_finite),
        within("high", trace.high, trace.low, greatest_finite),
        within("rounds", trace.rounds, 0U, 64U))
        .transform([&] {
            Plan plan{request, imaging_edge_trace_role_edges};
            const auto softened = static_cast<std::uint16_t>(std::ceil(3.0F * trace.deviation));
            const auto profiled = [&](const char* function, Resource read, Reach reach) {
                return plan.run({.function = function, .cut = scheduling_axis_flags_all, .weight = static_cast<float>(2U * softened + 1U)},
                    plan.picture(scheduling_format_rg32_float),
                    {.resources = {read}, .records = {Record{trace}}, .reach = {reach}});
            };
            const auto rows = profiled("imaging_edge_rows", plan.supplied(imaging_edge_trace_role_scene), {.across = softened, .down = 0U});
            const auto steps = profiled("imaging_edge_columns", rows, {.across = 0U, .down = softened});
            const auto crests = plan.run({.function = "imaging_edge_crests", .cut = scheduling_axis_flags_all},
                plan.picture(scheduling_format_r8_unorm),
                {.resources = {steps}, .records = {Record{trace}}, .reach = {Reach{.across = 1U, .down = 1U}}});
            const auto tiles = [](std::uint32_t pixels) static { return (pixels + edge_trace_tile - 1U) / edge_trace_tile; };
            const scheduling_pass linking{
                .function = "imaging_edge_links",
                .grid = {tiles(request.width), tiles(request.height), 1U},
                .unit = scheduling_unit_groups,
                .group = {edge_trace_tile, edge_trace_tile, 1U},
                .cut = scheduling_axis_flags_all
            };
            const auto links = std::ranges::fold_left(std::views::indices(trace.rounds), crests, [&](Resource held, std::uint32_t) {
                return plan.run(linking, plan.picture(scheduling_format_r8_unorm), {.resources = {held}, .reach = {Reach{.across = edge_trace_tile, .down = edge_trace_tile}}});
            });
            plan.output({.function = "imaging_edge_traced", .cut = scheduling_axis_flags_all},
                as_role(imaging_edge_trace_role_edges, plan.picture(scheduling_format_any)),
                {.resources = {links}, .reach = {Reach{}}});
            return plan;
        });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto imaging_edge_trace_plan(const imaging_edge_trace* trace, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*trace, *request); }, storage, size, refusal);
}
