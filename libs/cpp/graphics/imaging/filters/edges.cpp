#include "edges.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <numbers>
#include <ranges>
#include <span>

#include "distance_transform.h"
#include "distance_transform.hpp"
#include "graphics/imaging/analysis/structure_tensor.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/camera.h"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::each_row;
using scheduling::every;
using scheduling::Field_chain;
using scheduling::greatest_finite;
using scheduling::least_normal;
using scheduling::listed;
using scheduling::Plan;
using scheduling::Reach;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto contour_kinds = std::size_t{imaging_contour_kind_silhouette} + 1UZ;

// --- [TYPES] ---------------------------------------------------------------------------

struct Drawn {
    Resource marks{};
    Resource layer{};
    std::uint32_t mark{};
    std::uint32_t picture{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [EDGES]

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

// --- [LINES]

auto planned(const imaging_coherent_lines& lines, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return every(within("width", lines.width, least_normal, greatest_finite),
        within("threshold", lines.threshold, -greatest_finite, greatest_finite),
        within("softness", lines.softness, 0.0, greatest_finite),
        within("coherence", lines.coherence, 0.0, greatest_finite),
        within("fill", lines.fill, 0.0, 65504.0),
        within("structure.deviation", lines.structure.deviation, 0.0, 4096.0))
        .transform([&] {
            Plan plan{request, imaging_coherent_lines_role_drawing};
            const auto content = plan.picture(scheduling_format_rgba16_float);
            const auto picture = plan.supplied(imaging_coherent_lines_role_picture);
            const auto given = plan.supplied(imaging_coherent_lines_role_form);
            const auto along = given != Resource::none ? given : form(plan, {{.picture = picture}}, content, lines.structure);
            const Record record{lines};
            const auto response = plan.run({.function = "imaging_line_response", .cut = scheduling_axis_flags_all}, content, {.resources = {picture, along}, .records = {record}});
            plan.output({.function = "imaging_line_joined", .cut = scheduling_axis_flags_all},
                as_role(imaging_coherent_lines_role_drawing, plan.picture(scheduling_format_any)),
                {.resources = {picture, response}, .records = {record}});
            return plan;
        });
}

// --- [CONTOURS]

auto carried(const imaging_contours& contours, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    constexpr double longest = std::numeric_limits<std::int16_t>::max();
    constexpr double guides = std::numeric_limits<std::uint64_t>::digits - imaging_contour_role_guide;
    const Plan plan{request, imaging_contour_role_drawing};
    const auto strokes = listed(contours.strokes, contours.stroke_count);
    const auto marks = listed(contours.marks, contours.mark_count);
    const auto marked = std::ranges::fold_left(strokes | std::views::transform(&imaging_contour_stroke::marks), 0UZ, std::plus{});
    const auto followed = std::ranges::fold_left(strokes | std::views::transform([](const auto& stroke) static { return Field_chain::of(stroke.fields).pictures; }), 0UZ, std::plus{});
    const auto drawable = [&](const imaging_contour_stroke& stroke, std::uint32_t row) {
        const auto& line = stroke.line;
        const bool spaced = line.wobble > 0.0F || line.breaks > 0.0F;
        return every(within("strokes.marks", stroke.marks, 1.0, guides, row),
            within("strokes.line.width", line.width, 0.0, greatest_finite, row),
            within("strokes.line.meters", line.meters, 0.0, plan.holds(imaging_contour_role_depth) ? greatest_finite : 0.0, row),
            within("strokes.line.alignment", line.alignment, -1.0, 1.0, row),
            within("strokes.line.wobble", line.wobble, 0.0, greatest_finite, row),
            within("strokes.line.breaks", line.breaks, 0.0, 1.0, row),
            within("strokes.line.spacing", line.spacing, spaced ? least_normal : 0.0, greatest_finite, row));
    };
    const auto guided = [&](const imaging_contour_mark& mark, std::uint32_t row) {
        const auto least = mark.kind == imaging_contour_kind_mask ? -greatest_finite : 0.0;
        const auto most = mark.kind == imaging_contour_kind_crease ? std::numbers::pi : greatest_finite;
        return every(within("marks", plan.holds(imaging_contour_role_guide + row - 1U) ? 1.0 : 0.0, 1.0, 1.0, row), within("marks.limit", mark.limit, least, most, row));
    };
    return every(within("width", request.width, 1.0, longest),
        within("height", request.height, 1.0, longest),
        within("stroke_count", contours.stroke_count, 1.0, guides),
        within("mark_count", contours.mark_count, marked, marked),
        within("marks", marked + followed, 1.0, guides),
        within("sheet.kept", contours.sheet.kept, 0.0, 1.0))
        .and_then([&] { return each_row(strokes, drawable); })
        .and_then([&] { return each_row(marks, guided); });
}

auto searched(Plan& plan, const imaging_contours& contours, Resource depth, const Drawn& held, std::uint32_t stroke) -> Resource {
    const auto count = listed(contours.strokes, contours.stroke_count)[stroke].marks;
    const auto marks = listed(contours.marks, contours.mark_count).subspan(held.mark, count);
    const auto turn_of = [&](std::uint32_t at) { return std::ranges::count(marks.first(at), marks[at].kind, &imaging_contour_mark::kind); };
    const auto turns = std::ranges::max(std::views::indices(count) | std::views::transform(turn_of)) + 1;
    return std::ranges::fold_left(std::views::indices(turns), held.marks, [&](Resource prior, std::ptrdiff_t turn) {
        std::array<float, contour_kinds> limits{};
        std::array<Resource, contour_kinds + 2UZ> reads{depth, prior};
        std::ranges::for_each(std::views::indices(count) | std::views::filter([&](std::uint32_t at) { return turn_of(at) == turn; }), [&](std::uint32_t at) {
            const auto& mark = marks[at];
            limits.at(mark.kind) = mark.limit;
            reads.at(mark.kind + 2UZ) = plan.supplied(imaging_contour_role_guide + held.mark + at);
        });
        const imaging_contour_search search{
            .light = limits[imaging_contour_kind_mask],
            .crease = std::cos(limits[imaging_contour_kind_crease]),
            .bend = limits[imaging_contour_kind_silhouette],
            .orthographic = contours.sheet.lens.kind == shading_camera_projection_orthographic ? 1U : 0U,
            .stroke = stroke + 1U
        };
        return plan.run({.function = "imaging_contour_marks", .cut = scheduling_axis_flags_all},
            plan.picture(scheduling_format_rgba32_float),
            {.resources = {std::from_range, reads}, .records = {Record{search}}});
    });
}

auto drawn(const imaging_contours& contours, const scheduling_request& request) -> Plan {
    Plan plan{request, imaging_contour_role_drawing};
    const auto strokes = listed(contours.strokes, contours.stroke_count);
    const auto first_picture = std::uint32_t{imaging_contour_role_guide} + static_cast<std::uint32_t>(contours.mark_count);
    const auto depth = plan.supplied(imaging_contour_role_depth);
    const auto under = plan.supplied(imaging_contour_role_under);
    const auto over = [&](const Drawn& held, std::uint32_t index) {
        const auto& stroke = strokes[index];
        const bool last = index + 1U == strokes.size();
        const auto own = listed(contours.marks, contours.mark_count).subspan(held.mark, stroke.marks);
        const bool sided = !std::ranges::all_of(own, [](const imaging_contour_mark& mark) static { return mark.kind == imaging_contour_kind_mask; });
        const auto marks = searched(plan, contours, depth, held, index);
        const imaging_distance_transform sought{
            .threshold = 0.0F, .first = 0b0001U, .second = sided ? 0b0010U : 0U, .complement = 0U, .across = metal_wrap_mode_code_clamp, .down = metal_wrap_mode_code_clamp, .texel_size = {1.0F, 1.0F}
        };
        const auto labels = Nearest_sites::of(plan, sought, marks, request.width, request.height).labels(plan, plan.picture(scheduling_format_rgba16_unorm));
        const auto chain = Field_chain::of(stroke.fields);
        const imaging_contour_sheet sheet{.lens = contours.sheet.lens, .canvas = contours.sheet.canvas, .paper = last ? contours.sheet.paper : packed_float4{}, .kept = contours.sheet.kept};
        const auto layer = plan.run({.function = "imaging_contour_drawn", .constants = &chain.form, .constant_count = 1U, .cut = scheduling_axis_flags_all},
            last ? as_role(imaging_contour_role_drawing, plan.picture(scheduling_format_any)) : plan.picture(scheduling_format_rgba16_float),
            {.resources = {labels, marks, held.layer, last ? under : Resource::none},
                .records = {Record{stroke.line}, Record{sheet}, Record{chain.bytes}},
                .handles = chain.handles(plan, held.picture, 2U)});
        return Drawn{.marks = marks, .layer = layer, .mark = held.mark + stroke.marks, .picture = held.picture + chain.pictures};
    };
    static_cast<void>(std::ranges::fold_left(std::views::indices(static_cast<std::uint32_t>(strokes.size())), Drawn{.picture = first_picture}, over));
    return plan;
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto imaging_edge_trace_plan(const imaging_edge_trace* trace, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*trace, *request); }, storage, size, refusal);
}

extern "C" auto imaging_coherent_lines_plan(const imaging_coherent_lines* lines, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept
    -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*lines, *request); }, storage, size, refusal);
}

extern "C" auto imaging_contours_plan(const imaging_contours* contours, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated(
        [&] { return graphics::imaging::carried(*contours, *request).transform([&] { return graphics::imaging::drawn(*contours, *request); }); }, storage, size, refusal);
}
