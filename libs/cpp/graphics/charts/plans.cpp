#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>

#include "cells.h"
#include "flow.h"
#include "graphics/scheduling/ordering.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/value_scale.h"
#include "graphics/vector/ribbons.h"
#include "series.h"

namespace graphics::charts {

namespace {

using scheduling::as_role;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CELLS]

auto ranked(Plan& plan, Resource values, const chart_scaled& scaled, std::uint32_t count) -> Resource {
    const Record settings{scaled};
    auto room = scheduling::counts(chart_rank_bins);
    room.zeroed = 1U;
    const auto counts = plan.run({.function = "chart_rank_counts", .grid = {scaled.lattice.columns, scaled.lattice.rows, 1U}}, room, {.resources = {values}, .records = {settings}});
    const auto table = as_role(chart_scaled_role_ranks, plane(scheduling_format_r32_float, count, 1U));
    return plan.run({.function = "chart_rank_values"}, table, {.resources = {summed(plan, counts, chart_rank_bins)}, .records = {Record{count}}});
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
            plan.output({.function = "chart_scaled_colors", .weight = taps}, as_role(chart_scaled_role_picture, any), reads);
            return plan;
        });
}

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
            plan.output({.function = "chart_bins_measured"},
                as_role(chart_bins_role_picture, plane(scheduling_format_rgba32_float, columns, rows)),
                {.resources = {bins}, .records = {settings, Record{drawing.crowding}}});
            plan.output({.function = "chart_bins_mixed"},
                as_role(chart_bins_role_tints, plane(scheduling_format_rgba16_float, columns, rows)),
                {.resources = {bins}, .records = {settings, Record{drawing.colors}, Record{scheduling::listed(drawing.knots, drawing.knot_count)}}});
            return plan;
        });
}

// --- [SERIES]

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
        plan.output({.function = "chart_series_lines", .grid = {drawing.count, 1U, 1U}, .unit = scheduling_unit_simdgroups},
            lines,
            {.resources = {buckets}, .records = {Record{drawing.frame}, Record{drawing.buckets}, Record{scheduling::listed(drawing.lines, drawing.count)}}});
        return plan;
    });
}

// --- [FLOW]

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
            plan.output({.function = "chart_flow_streaks", .cut = scheduling_axis_flags_all, .weight = static_cast<float>(4U * flow.steps)},
                as_role(chart_flow_role_streaks, plane(scheduling_format_rgba32_float, request.width, request.height)),
                {.resources = {field, noise}, .records = {settings}});
            plan.output({.function = "chart_flow_arrows", .grid = {flow.columns, rows, 1U}},
                as_role(chart_flow_role_arrows, scheduling::buffer(std::uint64_t{flow.columns} * rows * sizeof(chart_arrow))),
                {.resources = {vectors}, .records = {settings}});
            return plan;
        });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto chart_scaled_plan(const chart_scaled_drawing* drawing, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::charts::planned(*drawing, *request); }, storage, size, refusal);
}

extern "C" auto chart_bins_plan(const chart_bins_drawing* drawing, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::charts::planned(*drawing, *request); }, storage, size, refusal);
}

extern "C" auto chart_series_plan(const chart_series_drawing* drawing, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::charts::planned(*drawing, *request); }, storage, size, refusal);
}

extern "C" auto chart_flow_plan(const chart_flow_drawing* drawing, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::charts::planned(*drawing, *request); }, storage, size, refusal);
}
