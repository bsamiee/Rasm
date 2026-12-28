#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>

#include "cells.h"
#include "data/outcomes/borrowed.hpp"
#include "flow.h"
#include "graphics/scheduling/ordering.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/value_scale.h"
#include "graphics/vector/paints.h"
#include "graphics/vector/ribbons.h"
#include "marks.h"
#include "series.h"

namespace graphics::charts {

namespace {

using scheduling::as_role;
using scheduling::every;
using scheduling::greatest_finite;
using scheduling::least_normal;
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
    return every(within("scaled.lattice.columns", scaled.lattice.columns, 1.0, side),
        within("scaled.lattice.rows", scaled.lattice.rows, 1.0, side),
        within("ranks", drawing.ranks, needs_ranks ? 2.0 : 0.0, chart_most_ranks))
        .transform([&] {
            Plan plan{request, chart_scaled_role_picture};
            const auto any = plan.picture(scheduling_format_any);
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
                .records = {Record{scaled}, Record{data::outcomes::borrowed(drawing.knots, drawing.knot_count)}}
            };
            reads.handles.resize(needs_ranks ? 1U : 0U, {.record = 0U, .offset = offsetof(chart_scaled, ranks), .texture = table});
            plan.output({.function = "chart_scaled_colors", .weight = taps}, as_role(chart_scaled_role_picture, any), reads);
            return plan;
        });
}

auto planned(const chart_bins_drawing& drawing, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto& lattice = drawing.binning.lattice;
    const auto side = double{UINT16_MAX};
    return every(within("binning.lattice.columns", lattice.columns, 1.0, side),
        within("binning.lattice.rows", lattice.rows, 1.0, side),
        within("binning.categories", drawing.binning.categories, 0.0, chart_most_categories))
        .transform([&] {
            Plan plan{request, chart_bins_role_picture};
            const Record settings{drawing.binning};
            const auto held = as_role(chart_bins_role_bins, scheduling::buffer(chart_bins_size(drawing.binning), true));
            const auto bins = plan.run({.function = "chart_bins_add", .grid = {drawing.rows, 1U, 1U}, .cut = scheduling_axis_flags_x}, held, {.records = {settings}});
            plan.output({.function = "chart_bins_measured"},
                as_role(chart_bins_role_picture, plane(scheduling_format_rgba32_float, lattice.columns, lattice.rows)),
                {.resources = {bins}, .records = {settings, Record{drawing.crowding}}});
            plan.output({.function = "chart_bins_mixed"},
                as_role(chart_bins_role_tints, plane(scheduling_format_rgba16_float, lattice.columns, lattice.rows)),
                {.resources = {bins}, .records = {settings, Record{drawing.colors}, Record{data::outcomes::borrowed(drawing.knots, drawing.knot_count)}}});
            return plan;
        });
}

// --- [MARKS]

auto planned(const chart_marks_drawing& drawing, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto& marks = drawing.marks;
    const auto most = double{UINT32_MAX - 1U};
    return every(within("marks.count", marks.count, 1.0, most), within("marks.shapes", marks.shapes, 1.0, most)).transform([&] {
        Plan plan{request, chart_marks_role_rows};
        const auto gives_way = plan.holds(chart_marks_role_bins);
        auto shown = marks;
        shown.crowding = gives_way ? marks.crowding : chart_crowding{};
        const auto cells = std::uint64_t{marks.lattice.columns} * marks.lattice.rows;
        const auto bins = gives_way ? plan.supplied(chart_marks_role_bins, scheduling::buffer(cells * sizeof(chart_bin))) : plan.scratch(scheduling::buffer(sizeof(chart_bin), true));
        const auto seen = plan.run({.function = "chart_marks_seen", .grid = {marks.count, 1U, 1U}, .cut = scheduling_axis_flags_x},
            scheduling::counts(marks.count),
            {.resources = {bins}, .records = {Record{shown}, Record{data::outcomes::borrowed(drawing.shapes, marks.shapes)}}});
        const auto sums = summed(plan, seen, marks.count);
        kept(plan, sums, marks.count, Resource::none, plan.result(chart_marks_role_rows, scheduling::counts(marks.count)));
        plan.output({.function = "chart_marks_counted", .grid = {1U, 1U, 1U}},
            as_role(chart_marks_role_counts, scheduling::buffer(4U * sizeof(std::uint32_t))),
            {.resources = {sums}, .records = {Record{marks.count}}});
        return plan;
    });
}

// --- [SERIES]

auto planned(const chart_series_drawing& drawing, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto count = drawing.buckets.count;
    return every(within("buckets.count", count, 1.0, chart_most_buckets), within("count", drawing.count, 1.0, UINT16_MAX)).transform([&] {
        Plan plan{request, chart_series_role_runs};
        const auto rows = [&](chart_series_role role, std::size_t each, std::size_t size) { return as_role(role, scheduling::buffer(std::uint64_t{drawing.count} * each * size)); };
        const auto joints = std::size_t{count} * chart_joints_per_bucket;
        const auto series = Record{data::outcomes::borrowed(drawing.series, drawing.count)};
        const auto buckets = plan.run({.function = "chart_series_buckets", .grid = {count, drawing.count, 1U}, .unit = scheduling_unit_simdgroups},
            rows(chart_series_role_buckets, count, sizeof(chart_bucket)),
            {.records = {series, Record{drawing.buckets}, Record{drawing.frame}}});
        const auto anchors = scheduling::buffer(std::uint64_t{drawing.count} * chart_anchors_per_line * sizeof(chart_anchor), true);
        const auto held = plan.kept(chart_series_role_anchors, anchors);
        const auto lined = [&](chart_series_role role, std::size_t each, std::size_t size) { return plan.result(role, rows(role, each, size)); };
        plan.update({.function = "chart_series_lines", .grid = {drawing.count, 1U, 1U}, .unit = scheduling_unit_simdgroups},
            std::array{
                lined(chart_series_role_joints, joints, sizeof(vector_joint)),
                lined(chart_series_role_distances, joints, sizeof(float)),
                lined(chart_series_role_counts, 1U, sizeof(scheduling_pass::grid)),
                lined(chart_series_role_runs, chart_series_runs(drawing.buckets), sizeof(vector_ribbon)),
                held.next
            },
            {.resources = {buckets, held.previous == Resource::none ? plan.scratch(anchors) : held.previous},
                .records = {Record{drawing.frame}, Record{drawing.buckets}, Record{data::outcomes::borrowed(drawing.lines, drawing.count)}, series}},
            scheduling_access_written);
        return plan;
    });
}

// --- [FLOW]

auto planned(const chart_flow_drawing& drawing, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    auto flow = drawing.flow;
    const auto arrows = chart_flow_arrows_over(flow, static_cast<float>(request.width), static_cast<float>(request.height));
    const auto rows = static_cast<std::uint32_t>(arrows.y);
    flow.columns = static_cast<std::uint32_t>(arrows.x);
    return every(within("flow.steps", flow.steps, 1.0, chart_flow_most_steps),
        within("flow.axes", std::abs(flow.axes.x) + std::abs(flow.axes.y), least_normal, greatest_finite),
        within("flow.reference", flow.reference, least_normal, greatest_finite),
        within("flow.grain", flow.grain, 0.5, greatest_finite),
        within("flow.spacing", flow.spacing, 1.0, greatest_finite),
        within("trails.stations", drawing.trails.stations, 0.0, chart_trail_most_stations),
        within("trails.density", drawing.trails.density, 0.0, 1.0),
        within("trails.thickness", drawing.trails.thickness, 0.0, greatest_finite),
        within("trails.strength", drawing.trails.strength, 0.0, greatest_finite),
        within("trails.fading", drawing.trails.fading, 0.0, greatest_finite))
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
                as_role(chart_flow_role_streaks, plan.picture(scheduling_format_rgba32_float)),
                {.resources = {field, noise}, .records = {settings}});
            plan.output({.function = "chart_flow_arrows", .grid = {flow.columns, rows, 1U}},
                as_role(chart_flow_role_arrows, scheduling::buffer(std::uint64_t{flow.columns} * rows * sizeof(chart_arrow))),
                {.resources = {vectors}, .records = {settings}});
            const auto each = [&](chart_flow_role role, std::size_t count, std::size_t size) { return as_role(role, scheduling::buffer(std::uint64_t{flow.columns} * rows * count * size)); };
            const auto stations = std::max(drawing.trails.stations, 2U);
            const auto factors = [&](chart_flow_role role) { return plan.supplied(role, plane(scheduling_format_any, 0U, 0U)); };
            plan.output({.function = "chart_flow_trails", .grid = {flow.columns, rows, 1U}},
                std::array{
                    each(chart_flow_role_joints, stations, sizeof(vector_joint)),
                    each(chart_flow_role_distances, stations, sizeof(float)),
                    each(chart_flow_role_paths, 1U, sizeof(vector_ribbon_path)),
                    each(chart_flow_role_trails, 1U, sizeof(vector_ribbon)),
                    each(chart_flow_role_paints, 1U, sizeof(vector_paint))
                },
                {.resources = {field, factors(chart_flow_role_density), factors(chart_flow_role_thickness), factors(chart_flow_role_strength)},
                    .records = {settings, Record{drawing.trails}, Record{data::outcomes::borrowed(drawing.knots, drawing.knot_count)}}});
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

extern "C" auto chart_marks_plan(const chart_marks_drawing* drawing, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::charts::planned(*drawing, *request); }, storage, size, refusal);
}

extern "C" auto chart_series_plan(const chart_series_drawing* drawing, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::charts::planned(*drawing, *request); }, storage, size, refusal);
}

extern "C" auto chart_flow_plan(const chart_flow_drawing* drawing, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::charts::planned(*drawing, *request); }, storage, size, refusal);
}
