#include "bins.h"

#include <cstddef>
#include <cstdint>
#include <expected>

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

auto planned(const chart_bins_drawing& drawing, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto& [across, up, columns, rows, first, cell] = drawing.binning.lattice;
    const auto side = double{UINT16_MAX};
    return within("binning.lattice.columns", columns, 1.0, side)
        .and_then([&] { return within("binning.lattice.rows", rows, 1.0, side); })
        .and_then([&] { return within("binning.categories", drawing.binning.categories, 0.0, chart_most_categories); })
        .transform([&] {
            Plan plan{request, chart_bins_role_picture};
            const Record settings{drawing.binning};
            const auto held = as_role(chart_bins_role_bins, scheduling::buffer(chart_bins_size(drawing.binning), true));
            const auto bins = plan.run({.function = "chart_bins_add", .grid = {drawing.rows, 1U, 1U}, .cut = scheduling_axis_flags_x}, held, {.records = {settings}});
            plan.run({.function = "chart_bins_measured"},
                as_role(chart_bins_role_picture, plane(scheduling_format_rgba32_float, columns, rows)),
                {.resources = {bins}, .records = {settings, Record{drawing.crowding}}});
            plan.run({.function = "chart_bins_mixed"},
                as_role(chart_bins_role_tints, plane(scheduling_format_rgba16_float, columns, rows)),
                {.resources = {bins}, .records = {settings, Record{drawing.colors}, Record{scheduling::listed(drawing.knots, drawing.knot_count)}}});
            return plan;
        });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto chart_bins_plan(const chart_bins_drawing* drawing, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::charts::planned(*drawing, *request); }, storage, size, refusal);
}
