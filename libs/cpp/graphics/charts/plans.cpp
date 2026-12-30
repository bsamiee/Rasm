#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <initializer_list>
#include <iterator>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "cells.h"
#include "data/outcomes/borrowed.hxx"
#include "flow.h"
#include "frame.h"
#include "graphics/scheduling/ordering.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/fields/control.h"
#include "graphics/shading/value_scale.h"
#include "marks.h"
#include "series.h"

namespace graphics::charts {

namespace {

using scheduling::as_role;
using scheduling::buffer;
using scheduling::Control_name;
using scheduling::each_row;
using scheduling::every;
using scheduling::greatest_finite;
using scheduling::least_normal;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;
using scheduling::within_limits;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [INK]

template <typename Row>
auto optional_buffer(Plan& plan, std::uint32_t role, std::uint64_t count, bool required) -> Resource {
    return required ? plan.required(role, buffer<Row>(count)) : plan.scratch(buffer<Row>(1U, true));
}

auto knots_of(Plan& plan, std::uint32_t role, const std::ranges::input_range auto& channels) -> Resource {
    const auto held = std::ranges::fold_left(
        channels, std::uint64_t{}, [](std::uint64_t end, const chart_channel& channel) static { return channel.knots > 0U ? std::max(end, std::uint64_t{channel.first} + channel.knots) : end; });
    return optional_buffer<field_knot>(plan, role, held, held > 0U);
}

auto channels_of(const chart_rows& rows [[clang::lifetimebound]], const chart_rows& earlier [[clang::lifetimebound]]) {
    const auto channels = [](const chart_rows& set) static { return std::array{std::cref(set.radius), std::cref(set.turn), std::cref(set.color), std::cref(set.opacity)}; };
    return std::views::concat(channels(rows), channels(earlier));
}

auto ranked_by_tables(const std::ranges::input_range auto& channels) -> std::expected<void, scheduling_refusal> {
    return each_row(std::ranges::ref_view{channels}, [](const chart_channel& channel, std::uint32_t row) static {
        return within("channels.scale.transfer", channel.scale.transfer, 0.0, channel.ranks.handle != 0U ? shading_value_transfer_ranked : shading_value_transfer_power, row);
    });
}

auto lattice_within(const chart_lattice& lattice, Control_name columns, Control_name rows) -> std::expected<void, scheduling_refusal> {
    return every(within(columns, lattice.columns, 1.0, UINT16_MAX), within(rows, lattice.rows, 1.0, UINT16_MAX));
}

auto inked(Plan& plan,
    const auto& vertex,
    const auto& fragment,
    Record settings,
    std::initializer_list<Resource> pixels,
    std::initializer_list<Resource> corners = {},
    std::uint32_t instances = 1U,
    Resource counted = Resource::none) -> void {
    const scheduling_target target{.resource = std::to_underlying(plan.result(chart_ink_role_picture, plan.picture())), .access = scheduling_access_updated, .blend = scheduling_blend_over};
    const scheduling_draw draw{.vertex = std::data(vertex), .targets = &target, .target_count = 1U, .primitive = scheduling_primitive_triangle_strip, .comparison = scheduling_comparison_always};
    std::vector<scheduling_argument> arguments{};
    settings.stages.push_back(scheduling_stage_vertex);
    arguments.reserve(pixels.size() + corners.size() + settings.stages.size());
    std::ranges::for_each(std::views::zip(settings.stages, std::array{pixels, corners}), [&](const auto& reads) {
        const auto& [stage, resources] = reads;
        const auto argument = [&](std::uint32_t slot, Resource resource) { return plan.binding(resource, scheduling_access_read, slot, stage); };
        arguments.append_range(std::views::zip_transform(argument, std::views::iota(0U), resources));
    });
    plan.add({.function = std::data(fragment), .draw = &draw, .grid = {4U, instances, 1U}, .counted = std::to_underlying(counted)}, std::move(arguments), {.records = {std::move(settings)}});
}

// --- [CELLS]

auto planned(const chart_scaled_drawing& drawing, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto& scaled = drawing.scaled;
    const auto needs_ranks = scaled.scale.transfer == shading_value_transfer_ranked;
    return every(lattice_within(scaled.lattice, "scaled.lattice.columns", "scaled.lattice.rows"), within("ranks", drawing.ranks, needs_ranks ? 2.0 : 0.0, chart_most_ranks)).transform([&] {
        Plan plan{request, chart_scaled_role_picture};
        const auto cells = plane(scheduling_format_any, scaled.lattice.columns, scaled.lattice.rows);
        const auto values = plan.supplied(chart_scaled_role_values, cells);
        const auto ranked = [&] -> std::vector<scheduling::Handle> {
            const auto counts = plan.run({.function = "chart_rank_counts", .grid = {scaled.lattice.columns, scaled.lattice.rows, 1U}},
                scheduling::counts(chart_rank_bins, true),
                {.resources = {values}, .records = {Record{scaled}}});
            const auto table = plan.run({.function = "chart_rank_values"},
                as_role(chart_scaled_role_ranks, plane(scheduling_format_r32_float, drawing.ranks, 1U)),
                {.resources = {summed(plan, counts, chart_rank_bins)}, .records = {Record{drawing.ranks}}});
            return {{.record = 0U, .offset = offsetof(chart_scaled, ranks), .texture = table}};
        };
        auto handles = needs_ranks ? ranked() : std::vector<scheduling::Handle>{};
        plan.output({.function = "chart_scaled_colors", .weight = 5.0F},
            as_role(chart_scaled_role_picture, plan.picture()),
            {.resources =
                    {values, plan.supplied(chart_scaled_role_covered), plan.supplied(chart_scaled_role_labels), plan.supplied(chart_scaled_role_tones), plan.supplied(chart_scaled_role_tints, cells)},
                .records = {Record{scaled}, Record{data::outcomes::borrowed(drawing.knots, drawing.knot_count)}},
                .handles = std::move(handles)});
        return plan;
    });
}

auto planned(const chart_binning& binning, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto& lattice = binning.lattice;
    return every(lattice_within(lattice, "lattice.columns", "lattice.rows"),
        within("rows.count", binning.rows.count, 1.0, UINT32_MAX),
        within("category.knots", binning.category.knots, 0.0, chart_most_categories))
        .transform([&] {
            Plan plan{request, chart_bins_role_picture};
            const Record settings{binning};
            const auto bins = plan.run({.function = "chart_bins_add", .grid = {binning.rows.count, 1U, 1U}, .cut = scheduling_axis_flags_x},
                as_role(chart_bins_role_bins, buffer(chart_bins_size(binning), true)),
                {.records = {settings}});
            plan.output({.function = "chart_bins_measured"},
                as_role(chart_bins_role_picture, plane(scheduling_format_rgba32_float, lattice.columns, lattice.rows)),
                {.resources = {bins}, .records = {settings}});
            plan.output({.function = "chart_bins_mixed"},
                as_role(chart_bins_role_tints, plane(scheduling_format_rgba16_float, lattice.columns, lattice.rows)),
                {.resources = {bins, knots_of(plan, chart_bins_role_knots, std::span{&binning.category, 1UZ})}, .records = {settings}});
            return plan;
        });
}

// --- [MARKS]

auto planned(const chart_marks& marks, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto count = std::max(marks.rows.count, marks.earlier.count);
    const auto most = UINT32_MAX - 1U;
    const auto channels = channels_of(marks.rows, marks.earlier);
    return every(within("rows.count", count, 1.0, most), within("shapes", marks.shapes, 1.0, most), ranked_by_tables(channels)).transform([&] {
        Plan plan{request, chart_ink_role_picture};
        const auto gives_way = plan.holds(chart_ink_role_bins);
        auto shown = marks;
        shown.crowding = gives_way ? marks.crowding : chart_crowding{};
        Record settings{shown};
        const auto knots = knots_of(plan, chart_ink_role_knots, channels);
        const auto shapes = plan.required(chart_ink_role_shapes, buffer<chart_shape>(marks.shapes));
        const auto bins = optional_buffer<chart_bin>(plan, chart_ink_role_bins, std::uint64_t{marks.lattice.columns} * marks.lattice.rows, gives_way);
        const auto seen =
            plan.run({.function = "chart_marks_seen", .grid = {count, 1U, 1U}, .cut = scheduling_axis_flags_x}, scheduling::counts(count), {.resources = {knots, shapes, bins}, .records = {settings}});
        const auto sums = summed(plan, seen, count);
        const auto rows = kept(plan, sums, count);
        const auto corners = plan.run({.function = "chart_marks_counted", .grid = {1U, 1U, 1U}}, buffer<std::array<std::uint32_t, 4>>(), {.resources = {sums}, .records = {Record{count}}});
        const auto atlas = plan.supplied(chart_ink_role_atlas, scheduling::any_size(plan.picture(scheduling_format_rgba16_float)));
        inked(plan, "chart_marks_vertex", "chart_marks_fragment", std::move(settings), {atlas, shapes}, {knots, shapes, bins, rows}, 1U, corners);
        return plan;
    });
}

auto planned(const chart_bars& bars, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto count = std::max(bars.rows.count, bars.earlier.count);
    const auto channels = channels_of(bars.rows, bars.earlier);
    return every(within("rows.count", count, 1.0, UINT32_MAX), ranked_by_tables(channels)).transform([&] {
        Plan plan{request, chart_ink_role_picture};
        const auto raised = plan.holds(chart_ink_role_cushions);
        auto shown = bars;
        shown.ambient = raised ? bars.ambient : 1.0F;
        const auto cushions = optional_buffer<chart_cushion>(plan, chart_ink_role_cushions, count, raised);
        const auto knots = knots_of(plan, chart_ink_role_knots, channels);
        inked(plan, "chart_bars_vertex", "chart_bars_fragment", Record{shown}, {knots, cushions}, {knots}, count);
        return plan;
    });
}

// --- [SERIES]

auto planned(const chart_series_drawing& drawing, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto count = drawing.buckets.count;
    return every(within("buckets.count", count, 1.0, chart_most_buckets), within("count", drawing.count, 1.0, UINT16_MAX)).transform([&] {
        Plan plan{request, chart_series_role_runs};
        const auto sized = [&](chart_series_role role, bool zeroed = false) { return as_role(role, buffer(chart_series_size(drawing.buckets, drawing.count, role), zeroed)); };
        const auto series = plan.required(chart_series_role_rows, sized(chart_series_role_rows));
        const auto lines = plan.required(chart_series_role_lines, sized(chart_series_role_lines));
        const auto buckets = plan.run({.function = "chart_series_buckets", .grid = {count, drawing.count, 1U}, .unit = scheduling_unit_simdgroups},
            sized(chart_series_role_buckets),
            {.resources = {series}, .records = {Record{drawing.buckets}, Record{drawing.frame}}});
        const auto anchors = sized(chart_series_role_anchors, true);
        const auto held = plan.kept(anchors);
        const auto lined = [&](chart_series_role role) { return plan.result(sized(role)); };
        plan.update({.function = "chart_series_lines", .grid = {drawing.count, 1U, 1U}, .unit = scheduling_unit_simdgroups},
            std::array{lined(chart_series_role_joints), lined(chart_series_role_distances), lined(chart_series_role_counts), lined(chart_series_role_runs), held.next},
            {.resources = {buckets, held.previous == Resource::none ? plan.scratch(anchors) : held.previous, lines, series}, .records = {Record{drawing.frame}, Record{drawing.buckets}}},
            scheduling_access_written);
        return plan;
    });
}

auto planned(const chart_band& band, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto last = band.lower == chart_series_none ? band.upper : std::max(band.upper, band.lower);
    const std::span channels{&band.color, 1UZ};
    return every(within("buckets.count", band.buckets.count, 1.0, chart_most_buckets), within("upper", last, 0.0, UINT16_MAX), ranked_by_tables(channels)).transform([&] {
        Plan plan{request, chart_ink_role_picture};
        const auto buckets = plan.required(chart_ink_role_buckets, buffer(chart_series_size(band.buckets, last + 1U, chart_series_role_buckets)));
        const auto knots = knots_of(plan, chart_ink_role_knots, channels);
        inked(plan, "chart_band_vertex", "chart_band_fragment", Record{band}, {knots, buckets});
        return plan;
    });
}

// --- [FLOW]

auto planned(const chart_flow_drawing& drawing, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto& [flow, width, height, trails] = drawing;
    const std::span channels{&trails.color, 1UZ};
    return every(within_limits(drawing, flow.steps, flow.reference, flow.grain, flow.spacing, trails.density, trails.thickness, trails.strength, trails.fading),
        within("flow.axes", std::abs(flow.axes.x) + std::abs(flow.axes.y), least_normal, greatest_finite),
        within("trails.stations", trails.stations, 0.0, chart_trail_most_stations),
        ranked_by_tables(channels))
        .transform([&] {
            const auto across = static_cast<float>(request.width);
            const auto down = static_cast<float>(request.height);
            const auto arrows = chart_flow_arrows_over(flow, across, down);
            auto shown = flow;
            shown.columns = static_cast<std::uint32_t>(arrows.x);
            const auto rows = static_cast<std::uint32_t>(arrows.y);
            Plan plan{request, chart_flow_role_streaks};
            const Record settings{shown};
            const auto vectors = plan.supplied(chart_flow_role_vectors, plane(scheduling_format_any, width, height));
            const auto tile = plane(scheduling_format_r16_float, chart_flow_tile, chart_flow_tile);
            const auto noise = plan.prepared(chart_flow_role_noise, tile, [tile, seed = flow.seed](Plan& made) {
                return made.run({.function = "chart_flow_noise"}, as_role(chart_flow_role_noise, tile), {.records = {Record{seed}}});
            });
            const auto field = plan.run({.function = "chart_flow_field"}, plane(scheduling_format_rgba16_float, width, height), {.resources = {vectors}, .records = {settings}});
            plan.output({.function = "chart_flow_streaks", .cut = scheduling_axis_flags_all, .weight = static_cast<float>(4U * flow.steps)},
                as_role(chart_flow_role_streaks, plan.picture(scheduling_format_rgba32_float)),
                {.resources = {field, noise}, .records = {settings}});
            const auto sized = [&](chart_flow_role role) { return as_role(role, buffer(chart_flow_size(drawing, across, down, role))); };
            plan.output({.function = "chart_flow_arrows", .grid = {shown.columns, rows, 1U}}, sized(chart_flow_role_arrows), {.resources = {vectors}, .records = {settings}});
            const auto factors = [&](chart_flow_role role) { return plan.supplied(role, plane(scheduling_format_any, 0U, 0U)); };
            plan.output({.function = "chart_flow_trails", .grid = {shown.columns, rows, 1U}},
                std::array{sized(chart_flow_role_joints), sized(chart_flow_role_distances), sized(chart_flow_role_paths), sized(chart_flow_role_trails), sized(chart_flow_role_paints)},
                {.resources = {field, factors(chart_flow_role_density), factors(chart_flow_role_thickness), factors(chart_flow_role_strength), knots_of(plan, chart_flow_role_knots, channels)},
                    .records = {settings, Record{trails}}});
            return plan;
        });
}

}

// --- [INTERFACE]

SCHEDULING_PLAN(chart_scaled, chart_scaled_drawing, drawing)
SCHEDULING_PLAN(chart_bins, chart_binning, binning)
SCHEDULING_PLAN(chart_marks, chart_marks, marks)
SCHEDULING_PLAN(chart_bars, chart_bars, bars)
SCHEDULING_PLAN(chart_band, chart_band, band)
SCHEDULING_PLAN(chart_series, chart_series_drawing, drawing)
SCHEDULING_PLAN(chart_flow, chart_flow_drawing, drawing)

}
