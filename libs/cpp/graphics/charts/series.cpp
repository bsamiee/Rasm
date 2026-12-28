#include "series.h"

#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/vector/ribbons.h"

namespace graphics::charts {

namespace {

using scheduling::as_role;
using scheduling::Plan;
using scheduling::Record;
using scheduling::within;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto planned(const chart_series_drawing& drawing, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto count = drawing.buckets.count;
    return within("buckets.count", count, 1.0, chart_most_buckets).and_then([&] { return within("count", drawing.count, 1.0, UINT16_MAX); }).transform([&] {
        Plan plan{request, chart_series_role_runs};
        const auto rows = [&](chart_series_role role, std::size_t each, std::size_t size) { return as_role(role, scheduling::buffer(std::uint64_t{drawing.count} * each * size)); };
        const auto joints = std::size_t{count} * chart_joints_per_bucket;
        const auto buckets = plan.run({.function = "chart_series_buckets", .grid = {count, drawing.count, 1U}, .unit = scheduling_unit_simdgroups},
            rows(chart_series_role_buckets, count, sizeof(chart_bucket)),
            {.records = {Record{scheduling::listed(drawing.series, drawing.count)}, Record{drawing.buckets}}});
        const std::array lines{
            rows(chart_series_role_joints, joints, sizeof(vector_joint)),
            rows(chart_series_role_distances, joints, sizeof(float)),
            rows(chart_series_role_counts, 1U, sizeof(scheduling_pass::grid)),
            rows(chart_series_role_runs, chart_series_runs(drawing.buckets), sizeof(vector_ribbon))
        };
        plan.run({.function = "chart_series_lines", .grid = {drawing.count, 1U, 1U}, .unit = scheduling_unit_simdgroups},
            lines,
            {.resources = {buckets}, .records = {Record{drawing.frame}, Record{drawing.buckets}, Record{scheduling::listed(drawing.lines, drawing.count)}}});
        return plan;
    });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto chart_series_plan(const chart_series_drawing* drawing, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::charts::planned(*drawing, *request); }, storage, size, refusal);
}
