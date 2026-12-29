#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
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

auto knots_of(Plan& plan, std::uint32_t role, const std::ranges::input_range auto& channels) -> Resource {
    const auto held = std::ranges::fold_left(
        channels, std::uint64_t{}, [](std::uint64_t end, const chart_channel& channel) static { return channel.knots > 0U ? std::max(end, std::uint64_t{channel.first} + channel.knots) : end; });
    return held > 0U ? plan.required(role, scheduling::buffer(held * sizeof(field_knot))) : plan.scratch(scheduling::buffer(sizeof(field_knot), true));
}

auto channels_of(const chart_rows& rows [[clang::lifetimebound]], const chart_rows& earlier [[clang::lifetimebound]]) {
    return std::array{
        std::cref(rows.radius),
        std::cref(rows.turn),
        std::cref(rows.color),
        std::cref(rows.opacity),
        std::cref(earlier.radius),
        std::cref(earlier.turn),
        std::cref(earlier.color),
        std::cref(earlier.opacity)
    };
}

auto ranked_by_tables(const std::ranges::input_range auto& channels) -> std::expected<void, scheduling_refusal> {
    return each_row(channels, [](const chart_channel& channel, std::uint32_t row) static {
        return within("channels.scale.transfer", channel.scale.transfer, 0.0, channel.ranks.handle != 0U ? shading_value_transfer_ranked : shading_value_transfer_power, row);
    });
}

auto vertex(std::uint32_t slot, Resource buffer) -> scheduling_argument {
    auto argument = scheduling::storage(slot, buffer);
    argument.stage = scheduling_stage_vertex;
    return argument;
}

auto inked(Plan& plan, scheduling_pass pass, const char* function, std::vector<scheduling_argument> arguments, Record settings) -> void {
    const scheduling_target target{
        .resource = std::to_underlying(plan.result(chart_ink_role_picture, plan.picture(scheduling_format_any))), .access = scheduling_access_updated, .blend = scheduling_blend_over
    };
    const scheduling_draw draw{.vertex = function, .targets = &target, .target_count = 1U, .primitive = scheduling_primitive_triangle_strip, .comparison = scheduling_comparison_always};
    pass.draw = &draw;
    plan.add(pass, std::move(arguments), {.records = {std::move(settings).read_by(scheduling_stage_main, scheduling_stage_vertex)}});
}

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
    const auto needs_ranks = scaled.scale.transfer == shading_value_transfer_ranked;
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

auto planned(const chart_binning& binning, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto& lattice = binning.lattice;
    const auto side = double{UINT16_MAX};
    return every(within("lattice.columns", lattice.columns, 1.0, side),
        within("lattice.rows", lattice.rows, 1.0, side),
        within("rows.count", binning.rows.count, 1.0, UINT32_MAX),
        within("category.knots", binning.category.knots, 0.0, chart_most_categories))
        .transform([&] {
            Plan plan{request, chart_bins_role_picture};
            const Record settings{binning};
            const auto held = as_role(chart_bins_role_bins, scheduling::buffer(chart_bins_size(binning), true));
            const auto bins = plan.run({.function = "chart_bins_add", .grid = {binning.rows.count, 1U, 1U}, .cut = scheduling_axis_flags_x}, held, {.records = {settings}});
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
    const auto most = double{UINT32_MAX - 1U};
    const auto channels = channels_of(marks.rows, marks.earlier);
    return every(within("rows.count", count, 1.0, most), within("shapes", marks.shapes, 1.0, most), ranked_by_tables(channels)).transform([&] {
        Plan plan{request, chart_ink_role_picture};
        const auto gives_way = plan.holds(chart_ink_role_bins);
        auto shown = marks;
        shown.crowding = gives_way ? marks.crowding : chart_crowding{};
        Record settings{shown};
        const auto cells = std::uint64_t{marks.lattice.columns} * marks.lattice.rows;
        const auto knots = knots_of(plan, chart_ink_role_knots, channels);
        const auto shapes = plan.required(chart_ink_role_shapes, scheduling::buffer(marks.shapes * sizeof(chart_shape)));
        const auto bins = gives_way ? plan.required(chart_ink_role_bins, scheduling::buffer(cells * sizeof(chart_bin))) : plan.scratch(scheduling::buffer(sizeof(chart_bin), true));
        const auto seen =
            plan.run({.function = "chart_marks_seen", .grid = {count, 1U, 1U}, .cut = scheduling_axis_flags_x}, scheduling::counts(count), {.resources = {knots, shapes, bins}, .records = {settings}});
        const auto sums = summed(plan, seen, count);
        const auto rows = kept(plan, sums, count);
        const auto corners = plan.run({.function = "chart_marks_counted", .grid = {1U, 1U, 1U}}, scheduling::buffer(4U * sizeof(std::uint32_t)), {.resources = {sums}, .records = {Record{count}}});
        const auto atlas = plan.supplied(chart_ink_role_atlas, scheduling::any_size(plan.picture(scheduling_format_rgba16_float)));
        inked(plan,
            {.function = "chart_marks_fragment", .grid = {4U, 1U, 1U}, .counted = std::to_underlying(corners)},
            "chart_marks_vertex",
            {scheduling::texture(0U, atlas), scheduling::storage(1U, shapes), vertex(0U, knots), vertex(1U, shapes), vertex(2U, bins), vertex(3U, rows)},
            std::move(settings));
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
        const auto cushions = raised ? plan.required(chart_ink_role_cushions, scheduling::buffer(count * sizeof(chart_cushion))) : plan.scratch(scheduling::buffer(sizeof(chart_cushion), true));
        const auto knots = knots_of(plan, chart_ink_role_knots, channels);
        inked(plan,
            {.function = "chart_bars_fragment", .grid = {4U, count, 1U}},
            "chart_bars_vertex",
            {scheduling::storage(0U, knots), scheduling::storage(1U, cushions), vertex(0U, knots)},
            Record{shown});
        return plan;
    });
}

// --- [SERIES]

auto planned(const chart_series_drawing& drawing, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto count = drawing.buckets.count;
    return every(within("buckets.count", count, 1.0, chart_most_buckets), within("count", drawing.count, 1.0, UINT16_MAX)).transform([&] {
        Plan plan{request, chart_series_role_runs};
        const auto sized = [&](chart_series_role role) { return as_role(role, scheduling::buffer(chart_series_size(drawing.buckets, drawing.count, role))); };
        const auto series = plan.required(chart_series_role_rows, sized(chart_series_role_rows));
        const auto lines = plan.required(chart_series_role_lines, sized(chart_series_role_lines));
        const auto buckets = plan.run({.function = "chart_series_buckets", .grid = {count, drawing.count, 1U}, .unit = scheduling_unit_simdgroups},
            sized(chart_series_role_buckets),
            {.resources = {series}, .records = {Record{drawing.buckets}, Record{drawing.frame}}});
        const auto anchors = as_role(chart_series_role_anchors, scheduling::buffer(chart_series_size(drawing.buckets, drawing.count, chart_series_role_anchors), true));
        const auto held = plan.kept(chart_series_role_anchors, anchors);
        const auto lined = [&](chart_series_role role) { return plan.result(role, sized(role)); };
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
        const auto buckets = plan.required(chart_ink_role_buckets, scheduling::buffer(chart_series_size(band.buckets, last + 1U, chart_series_role_buckets)));
        inked(plan,
            {.function = "chart_band_fragment", .grid = {4U, 1U, 1U}},
            "chart_band_vertex",
            {scheduling::storage(0U, knots_of(plan, chart_ink_role_knots, channels)), scheduling::storage(1U, buckets)},
            Record{band});
        return plan;
    });
}

// --- [FLOW]

auto planned(const chart_flow_drawing& drawing, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const std::span channels{&drawing.trails.color, 1UZ};
    return every(within_limits(drawing,
                     drawing.flow.steps,
                     drawing.flow.reference,
                     drawing.flow.grain,
                     drawing.flow.spacing,
                     drawing.trails.density,
                     drawing.trails.thickness,
                     drawing.trails.strength,
                     drawing.trails.fading),
        within("flow.axes", std::abs(drawing.flow.axes.x) + std::abs(drawing.flow.axes.y), least_normal, greatest_finite),
        within("trails.stations", drawing.trails.stations, 0.0, chart_trail_most_stations),
        ranked_by_tables(channels))
        .transform([&] {
            auto flow = drawing.flow;
            const auto width = static_cast<float>(request.width);
            const auto height = static_cast<float>(request.height);
            const auto arrows = chart_flow_arrows_over(flow, width, height);
            const auto rows = static_cast<std::uint32_t>(arrows.y);
            flow.columns = static_cast<std::uint32_t>(arrows.x);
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
            const auto each = [&](chart_flow_role role) { return as_role(role, scheduling::buffer(chart_flow_size(drawing, width, height, role))); };
            plan.output({.function = "chart_flow_arrows", .grid = {flow.columns, rows, 1U}}, each(chart_flow_role_arrows), {.resources = {vectors}, .records = {settings}});
            const auto factors = [&](chart_flow_role role) { return plan.supplied(role, plane(scheduling_format_any, 0U, 0U)); };
            plan.output({.function = "chart_flow_trails", .grid = {flow.columns, rows, 1U}},
                std::array{each(chart_flow_role_joints), each(chart_flow_role_distances), each(chart_flow_role_paths), each(chart_flow_role_trails), each(chart_flow_role_paints)},
                {.resources = {field, factors(chart_flow_role_density), factors(chart_flow_role_thickness), factors(chart_flow_role_strength), knots_of(plan, chart_flow_role_knots, channels)},
                    .records = {settings, Record{drawing.trails}}});
            return plan;
        });
}

}

// --- [INTERFACE]

extern "C" auto chart_scaled_plan(const chart_scaled_drawing* drawing, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*drawing, *request); }, storage, size, refusal);
}

extern "C" auto chart_bins_plan(const chart_binning* binning, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*binning, *request); }, storage, size, refusal);
}

extern "C" auto chart_marks_plan(const chart_marks* marks, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*marks, *request); }, storage, size, refusal);
}

extern "C" auto chart_bars_plan(const chart_bars* bars, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*bars, *request); }, storage, size, refusal);
}

extern "C" auto chart_band_plan(const chart_band* band, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*band, *request); }, storage, size, refusal);
}

extern "C" auto chart_series_plan(const chart_series_drawing* drawing, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*drawing, *request); }, storage, size, refusal);
}

extern "C" auto chart_flow_plan(const chart_flow_drawing* drawing, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*drawing, *request); }, storage, size, refusal);
}

}
