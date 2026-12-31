#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <initializer_list>
#include <iterator>
#include <limits>
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/parameters/parameter.h"
#include "graphics/scheduling/ordering.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/fields/control.h"
#include "graphics/shading/value_scale.h"
#include "graphics/vector/ribbons.h"
#include "graphics/vector/rows.hxx"

#include "cells.h"
#include "flow.h"
#include "frame.h"
#include "marks.h"
#include "series.h"

namespace graphics::charts {

namespace {

using scheduling::as_role;
using scheduling::buffer;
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

auto lattice_within(const chart_lattice& lattice) -> std::expected<void, scheduling_refusal> {
    return every(within("lattice.columns", lattice.columns, 1.0, UINT16_MAX), within("lattice.rows", lattice.rows, 1.0, UINT16_MAX));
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
    return every(within_limits(scaled),
        within("width", drawing.width, 1U, UINT16_MAX),
        within("scaled.lattice.columns", scaled.lattice.columns, 1U, drawing.width),
        within("scaled.lattice.rows", scaled.lattice.rows, 1U, UINT16_MAX),
        within("scaled.lattice.first", scaled.lattice.first, 0U, std::saturating_sub(drawing.width, 1U)),
        within("colors.knots.count", scaled.colors.knots.count, 0U, drawing.knots != nullptr ? drawing.knot_count : 0UZ),
        within("ranks", drawing.ranks, needs_ranks ? 2.0 : 0.0, chart_most_ranks))
        .transform([&] {
            Plan plan{request, chart_scaled_role_picture};
            const auto cells = plane(scheduling_format_any, drawing.width, scaled.lattice.rows);
            const auto values = plan.supplied(chart_scaled_role_values, cells);
            const auto ranked = [&] -> std::vector<scheduling::Handle> {
                const auto counts = plan.run({.function = "chart_rank_counts", .grid = {scaled.lattice.columns, scaled.lattice.rows, 1U}, .cut = scheduling_axis_flags_all},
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
                        {values,
                            plan.supplied(chart_scaled_role_covered),
                            plan.supplied(chart_scaled_role_labels),
                            plan.supplied(chart_scaled_role_tones),
                            plan.supplied(chart_scaled_role_tints, cells)},
                    .records = {Record{scaled}, scheduling::listed(data::outcomes::borrowed(drawing.knots, scaled.colors.knots.count), field_knot{})},
                    .handles = std::move(handles)});
            return plan;
        });
}

auto planned(const chart_binning& binning, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto& lattice = binning.lattice;
    return every(lattice_within(lattice), within("rows.count", binning.rows.count, 1.0, UINT32_MAX), within("category.knots", binning.category.knots, 0.0, chart_most_categories)).transform([&] {
        Plan plan{request, chart_bins_role_picture};
        const Record settings{binning};
        const auto bins = plan.run({.function = "chart_bins_add", .grid = {binning.rows.count, 1U, 1U}, .cut = scheduling_axis_flags_x},
            as_role(chart_bins_role_bins, buffer(chart_bins_size(binning), true)),
            {.records = {settings}});
        plan.output(
            {.function = "chart_bins_measured"}, as_role(chart_bins_role_picture, plane(scheduling_format_rgba32_float, lattice.columns, lattice.rows)), {.resources = {bins}, .records = {settings}});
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
    const auto gives_way = scheduling::includes(request.held, chart_ink_role_bins);
    const auto lattice = gives_way ? lattice_within(marks.lattice) : std::expected<void, scheduling_refusal>{};
    return every(within("rows.count", count, 1.0, most), within("shapes", marks.shapes, 1.0, most), ranked_by_tables(channels), lattice).transform([&] {
        Plan plan{request, chart_ink_role_picture};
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
        const auto drawn = [&](const auto& vertex, std::initializer_list<Resource> corners) { inked(plan, vertex, "chart_bars_fragment", Record{shown}, {knots, cushions}, corners, count); };
        plan.holds(chart_ink_role_buckets) ? drawn("chart_waveform_vertex", {knots, plan.required(chart_ink_role_buckets, buffer<chart_bucket>(count))}) : drawn("chart_bars_vertex", {knots});
        return plan;
    });
}

// --- [SERIES]

auto buckets_within(const chart_buckets& buckets, std::uint64_t lines) -> std::expected<void, scheduling_refusal> {
    constexpr auto limit = 0x1p24;
    const auto whole = std::trunc(buckets.first);
    return every(within("buckets.count", buckets.count, 1U, chart_most_buckets),
        within("buckets.size", buckets.size, least_normal, greatest_finite),
        within("buckets.first", buckets.first, -limit, limit - buckets.count),
        within("buckets.first", buckets.first, whole, whole),
        within("buckets.samples", buckets.samples, buckets.samples == 0U ? 0U : 2U * lines, UINT32_MAX - 1U),
        within("buckets.samples", buckets.samples % 2U, 0U, 0U));
}

auto planned(const chart_series_drawing& drawing, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto& [frame, bins, count] = drawing;
    const auto samples = bins.samples;
    constexpr auto amplitudes = scheduling::role_mask(chart_series_role_waveform);
    const auto waveform = request.wanted == amplitudes;
    return every(within("count", count, 1U, UINT16_MAX),
        buckets_within(bins, count),
        within("request.wanted", waveform ? 0U : request.wanted & amplitudes, 0U, 0U),
        within("buckets.samples", samples, 0U, waveform ? 0U : UINT32_MAX))
        .transform([&] {
            Plan plan{request, chart_series_role_runs};
            const Record settings{bins};
            const Record shown{frame};
            const auto sized = [&](chart_series_role role, bool zeroed = false) { return as_role(role, buffer(chart_series_size(bins, count, role), zeroed)); };
            const auto lined = [&](chart_series_role role) { return plan.result(sized(role)); };
            const auto series = plan.required(chart_series_role_rows, sized(chart_series_role_rows));
            const auto templates = waveform || request.wanted == scheduling::role_mask(chart_series_role_buckets) ? std::nullopt : std::optional{sized(chart_series_role_lines)};
            const auto drawing_lines = [&](const auto& draw) {
                std::ranges::for_each(templates, [&](const scheduling_resource& content) {
                    const auto anchors = sized(chart_series_role_anchors, true);
                    const auto held = plan.kept(anchors);
                    const auto lines = plan.required(chart_series_role_lines, content);
                    draw(lines, held.previous == Resource::none ? plan.scratch(anchors) : held.previous, held.next);
                });
            };
            const auto reduced = [&](const char* function, chart_series_role role, const scheduling::Reads& reads) {
                return plan.run({.function = function, .grid = {bins.count, count, 1U}, .unit = scheduling_unit_simdgroups, .cut = scheduling_axis_flags_all}, sized(role), reads);
            };
            const auto over_lines = [&](const char* function) {
                return scheduling_pass{.function = function, .grid = {count, 1U, 1U}, .unit = scheduling_unit_simdgroups, .cut = scheduling_axis_flags_x};
            };
            const auto over_samples = [&](const char* function) { return scheduling_pass{.function = function, .grid = {samples, 1U, 1U}, .cut = scheduling_axis_flags_x}; };
            const auto uniform = [&] {
                const auto buckets = reduced(
                    "chart_series_buckets", waveform ? chart_series_role_waveform : chart_series_role_buckets, {.resources = {series}, .records = {settings, shown, Record{std::uint32_t{waveform}}}});
                drawing_lines([&](Resource lines, Resource earlier, Resource next) {
                    plan.update(over_lines("chart_series_lines"),
                        std::array{
                            lined(chart_series_role_joints), lined(chart_series_role_distances), lined(chart_series_role_counts), lined(chart_series_role_runs), next, lined(chart_series_role_paths)
                        },
                        {.resources = {buckets, earlier, lines, series}, .records = {shown, settings}},
                        scheduling_access_written);
                });
            };
            const auto kept_whole = [&] {
                const auto offsets = plan.required(chart_series_role_offsets, sized(chart_series_role_offsets));
                const auto flags = templates ? scheduling::counts(samples) : buffer<std::uint32_t>();
                const auto rows = plan.run(over_samples("chart_series_samples"),
                    std::array{buffer<chart_sample>(samples), scheduling::pairs(samples), flags, flags},
                    {.resources = {series, offsets}, .records = {settings, shown, Record{count, std::uint32_t{templates.has_value()}}}});
                const auto order = scheduling::indexed(plan, rows[1], {.capacity = samples, .buckets = count * bins.count});
                const auto buckets = reduced("chart_series_summaries", chart_series_role_buckets, {.resources = {rows[0], order.sorted, order.starts}, .records = {settings}});
                drawing_lines([&](Resource lines, Resource earlier, Resource next) {
                    const auto points = scheduling::summed(plan, rows[2], samples);
                    const auto starts = scheduling::summed(plan, rows[3], samples);
                    const auto paths = lined(chart_series_role_paths);
                    const auto steps = plan.scratch(scheduling::counts(samples, true));
                    plan.update(over_samples("chart_series_compact"),
                        std::array{lined(chart_series_role_joints), lined(chart_series_role_runs), lined(chart_series_role_counts), paths, steps},
                        {.resources = {rows[0], rows[1], buckets, offsets, points, starts, lines}, .records = {shown, settings, Record{count}}},
                        scheduling_access_written);
                    const auto distances = vector::restarting_sums(plan, steps, samples, Resource::none, sized(chart_series_role_distances));
                    plan.update(over_lines("chart_series_anchors"), std::array{distances, next}, {.resources = {buckets, earlier, series, paths, points}, .records = {settings}});
                });
            };
            samples == 0U ? uniform() : kept_whole();
            return plan;
        });
}

// --- [BANDS]

MEANING("Index of the pieces of a band by their ends across, whose numbers a fragment visits in order") auto band_visits(Plan& plan, const chart_band& band, Resource paths, Resource joints)
    -> Resource {
    constexpr auto bits = std::uint32_t{std::numeric_limits<std::uint32_t>::digits};
    const auto samples = band.buckets.samples;
    const auto words = 1U + (samples - 1U) / bits;
    const auto levels = static_cast<std::uint32_t>(std::bit_width(words - 1U));
    const auto pairs = scheduling::pairs(samples);
    const auto over = [](const char* function, std::uint32_t count) static { return scheduling_pass{.function = function, .grid = {count, 1U, 1U}, .cut = scheduling_axis_flags_x}; };
    const auto pieces = plan.run(over("chart_band_pieces", samples),
        std::array{buffer<std::array<std::uint32_t, 4>>(std::uint64_t{samples} * 2U + std::uint64_t{words} * levels), pairs, pairs},
        {.resources = {paths, joints}, .records = {Record{band}}});
    const auto index = pieces[0];
    const auto sorted = [&](Resource ends) { return scheduling::sorted(plan, ends, {.capacity = samples, .first = 0U, .last = bits, .descending = 0U}); };
    const auto numbers = plan.scratch(pairs);
    const auto beside = plan.scratch(pairs);
    plan.update(over("chart_band_order", samples), std::array{index, numbers}, {.resources = {sorted(pieces[1]), sorted(pieces[2])}});
    const auto split = [&](Resource current, std::uint32_t bit) {
        const Record level{samples, words, bit};
        const auto counts = plan.scratch(scheduling::counts(2U * words));
        plan.update(over("chart_band_flags", words), std::array{index, counts}, {.resources = {current}, .records = {level}});
        const auto next = current == numbers ? beside : numbers;
        plan.update(over("chart_band_scatter", samples), std::array{index, next}, {.resources = {current, scheduling::summed(plan, counts, 2U * words)}, .records = {level}});
        return next;
    };
    const auto ordered = std::ranges::fold_left(std::views::indices(levels) | std::views::reverse, numbers, split);
    plan.update(over("chart_band_masks", words), index, {.resources = {ordered}, .records = {Record{samples}}});
    return index;
}

auto planned(const chart_band& band, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    constexpr auto most = UINT16_MAX - 1U;
    const auto last = band.lower == chart_series_none ? band.upper : std::max(band.upper, band.lower);
    const std::span channels{&band.color, 1UZ};
    return every(within("upper", band.upper, 0U, most),
        within("lower", last, 0U, most),
        within("monotone", band.monotone, 0U, 1U),
        buckets_within(band.buckets, std::uint64_t{last} + 1U),
        ranked_by_tables(channels))
        .transform([&] {
            Plan plan{request, chart_ink_role_picture};
            const auto knots = knots_of(plan, chart_ink_role_knots, channels);
            const auto made = [&](chart_ink_role role, chart_series_role result) { return plan.required(role, buffer(chart_series_size(band.buckets, last + 1U, result))); };
            const auto paths = made(chart_ink_role_paths, chart_series_role_paths);
            const auto joints = made(chart_ink_role_joints, chart_series_role_joints);
            const auto drawn = [&](const auto& fragment, Resource read) { inked(plan, "chart_band_vertex", fragment, Record{band}, {knots, read}, {paths}); };
            const bool ordered = band.buckets.samples == 0U || band.monotone != 0U || band.lower == band.upper;
            ordered ? drawn("chart_band_fragment", joints) : drawn("chart_band_visits_fragment", band_visits(plan, band, paths, joints));
            return plan;
        });
}

// --- [FLOW]

auto planned(const chart_flow_drawing& drawing, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto& [flow, width, height, trails] = drawing;
    constexpr auto moving = scheduling::role_mask(chart_flow_role_joints, chart_flow_role_distances, chart_flow_role_paths, chart_flow_role_trails, chart_flow_role_paints);
    const auto made = request.wanted & ~request.held;
    const bool traced = (made & moving) != 0U;
    const auto least = traced || scheduling::includes(made, chart_flow_role_arrows) ? 1U : 0U;
    const std::span channels{&trails.color, 1UZ};
    const auto across = static_cast<float>(request.width);
    const auto down = static_cast<float>(request.height);
    const auto arrows = chart_flow_arrows_over(flow, across, down);
    const auto trailed = [&] {
        return every(within_limits(drawing, trails.life, trails.tail, trails.pace, trails.time, trails.stations, trails.density, trails.thickness, trails.strength, trails.fading),
            within("trails.stations", chart_flow_size(drawing, across, down, chart_flow_role_joints) / sizeof(vector_joint), 1U, UINT32_MAX),
            ranked_by_tables(channels));
    };
    return every(scheduling::sized(request),
        within_limits(drawing, flow),
        within("flow.axes", std::abs(flow.axes.x) + std::abs(flow.axes.y), least_normal, greatest_finite),
        within("flow.step.x", chart_flow_pitch(flow.spacing, flow.step.x), least_normal, greatest_finite),
        within("flow.step.y", chart_flow_pitch(flow.spacing, flow.step.y), least_normal, greatest_finite),
        within("flow.columns", arrows.x, least, UINT32_MAX),
        within("flow.rows", arrows.y, least, UINT32_MAX),
        traced ? trailed() : std::expected<void, scheduling_refusal>{})
        .transform([&] {
            auto shown = flow;
            shown.columns = static_cast<std::uint32_t>(arrows.x);
            const auto rows = static_cast<std::uint32_t>(arrows.y);
            Plan plan{request, chart_flow_role_streaks};
            const Record settings{shown};
            const auto vectors = plan.supplied(chart_flow_role_vectors, plane(scheduling_format_any, width, height));
            const auto tile = plane(scheduling_format_r16_float, chart_flow_tile, chart_flow_tile);
            const auto noise = plan.prepared(chart_flow_role_noise, tile, [tile, seed = flow.seed](Plan& first) {
                return first.run({.function = "chart_flow_noise"}, as_role(chart_flow_role_noise, tile), {.records = {Record{seed}}});
            });
            const auto field = plan.run({.function = "chart_flow_field"}, plane(scheduling_format_rgba16_float, width, height), {.resources = {vectors}, .records = {settings}});
            plan.output({.function = "chart_flow_streaks", .cut = scheduling_axis_flags_all, .weight = static_cast<float>(4U * flow.steps)},
                as_role(chart_flow_role_streaks, plan.picture(scheduling_format_rgba32_float)),
                {.resources = {field, noise}, .records = {settings}});
            const auto sized = [&](chart_flow_role role) { return as_role(role, buffer(chart_flow_size(drawing, across, down, role), role == chart_flow_role_paints)); };
            plan.output(
                {.function = "chart_flow_arrows", .grid = {shown.columns, rows, 1U}, .cut = scheduling_axis_flags_all}, sized(chart_flow_role_arrows), {.resources = {vectors}, .records = {settings}});
            const auto factors = [&](chart_flow_role role) { return plan.supplied(role, plane(scheduling_format_any, 0U, 0U)); };
            plan.output({.function = "chart_flow_trails", .grid = {shown.columns, rows, 1U}, .cut = scheduling_axis_flags_all},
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
SCHEDULING_PLAN(chart_series, chart_series_drawing, drawing)
SCHEDULING_PLAN(chart_band, chart_band, band)
SCHEDULING_PLAN(chart_flow, chart_flow_drawing, drawing)

}
