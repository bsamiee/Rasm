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
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/parameters/vectors.h"
#include "distance_transform.h"
#include "distance_transform.hxx"
#include "graphics/imaging/analysis/structure_tensor.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/camera.h"

namespace graphics::imaging {

namespace {

using data::outcomes::borrowed;
using scheduling::any_size;
using scheduling::around;
using scheduling::as_role;
using scheduling::constant;
using scheduling::each_row;
using scheduling::entry_within_limits;
using scheduling::every;
using scheduling::fields_of;
using scheduling::greatest_finite;
using scheduling::includes;
using scheduling::inside_whole;
using scheduling::least_normal;
using scheduling::Plan;
using scheduling::Reach;
using scheduling::Record;
using scheduling::Resource;
using scheduling::sized;
using scheduling::standing_whole;
using scheduling::supplies;
using scheduling::texels;
using scheduling::whole_of;
using scheduling::within;
using scheduling::within_limits;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto contour_kinds = std::size_t{imaging_contour_kind_silhouette} + 1UZ;
constexpr auto guides = std::numeric_limits<std::uint64_t>::digits - imaging_contour_role_guide;

// --- [TYPES] ---------------------------------------------------------------------------

struct Drawn {
    Resource marks{};
    Resource layer{};
    std::uint32_t mark{};
    std::uint32_t picture{};
};

struct Line_reach {
    std::uint16_t stray{};
    std::uint16_t site{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [NEIGHBORHOODS]

auto filtered(const scheduling_request& request, std::span<const char> function, std::uint32_t picture, std::uint32_t made, const auto& settings, float radius) -> Plan {
    Plan plan{request, made};
    plan.output({.function = function.data()},
        as_role(made, plan.picture(scheduling_format_any)),
        {.resources = {plan.supplied(picture)}, .records = {Record{settings}}, .reach = {around(texels(radius > 0.0F ? radius + 1.0F : 0.0F))}});
    return plan;
}

auto planned(const imaging_edge_matte& edge, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return every(supplies(request, imaging_edge_matte_role_picture, "picture"), within_limits(edge)).transform([&] {
        return filtered(request, "imaging_edge_matte_picture", imaging_edge_matte_role_picture, imaging_edge_matte_role_matte, edge, edge.reach);
    });
}

auto planned(const imaging_adaptive_sharpen& sharpening, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return every(supplies(request, imaging_sharpening_role_picture, "picture"), within_limits(sharpening)).transform([&] {
        return filtered(request, "imaging_sharpen", imaging_sharpening_role_picture, imaging_sharpening_role_sharp, sharpening, sharpening.amount > 0.0F ? sharpening.radius : 0.0F);
    });
}

// --- [EDGES]

auto planned(const imaging_edge_trace& trace, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return every(within_limits(trace, trace.deviation, trace.rounds, trace.low), within("high", trace.high, trace.low, greatest_finite)).transform([&] {
        Plan plan{request, imaging_edge_trace_role_edges};
        const auto softened = texels(3.0F * trace.deviation);
        const auto profiled = [&](Resource read, Reach reach) {
            return plan.run({.function = "imaging_edge_steps", .weight = static_cast<float>(2U * softened + 1U)},
                plan.picture(scheduling_format_rg32_float),
                {.resources = {read}, .records = {Record{trace}}, .constants = {constant(imaging_edge_constant_down, reach.down > 0U)}, .reach = {reach}});
        };
        const auto rows = profiled(plan.supplied(imaging_edge_trace_role_scene), {.across = softened});
        const auto steps = profiled(rows, {.down = softened});
        const auto tiles = [](std::uint32_t pixels) static { return (pixels + imaging_edge_trace_tile - 1U) / imaging_edge_trace_tile; };
        const scheduling_pass linking{
            .function = "imaging_edge_links",
            .grid = {tiles(request.width), tiles(request.height), 1U},
            .unit = scheduling_unit_groups,
            .group = {imaging_edge_trace_tile, imaging_edge_trace_tile, 1U},
            .cut = scheduling_axis_flags_all
        };
        const auto traced = [&](const scheduling_pass& pass, std::uint32_t round, scheduling::Reads reads) {
            const bool last = round == trace.rounds;
            reads.constants.push_back(constant(imaging_edge_constant_final, last));
            return plan.run(pass, plan.picture(last ? scheduling_format_any : scheduling_format_r8_unorm), reads);
        };
        const auto crests = traced({.function = "imaging_edge_crests"}, 0U, {.resources = {steps}, .records = {Record{trace}}, .reach = {around(1U)}});
        const auto edges = std::ranges::fold_left(std::views::iota(1U, trace.rounds + 1U), crests, [&](Resource held, std::uint32_t round) {
            return traced(linking, round, {.resources = {held}, .reach = {around(imaging_edge_trace_tile)}});
        });
        plan.deliver(imaging_edge_trace_role_edges, edges);
        return plan;
    });
}

// --- [LINES]

auto planned(const imaging_coherent_lines& stated, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    auto lines = stated;
    lines.whole = whole_of(stated, request);
    const bool part = lines.whole.x != request.width || lines.whole.y != request.height;
    return every(within_limits(stated), inside_whole(stated, request), supplies(request, imaging_coherent_lines_role_form, "form", part)).transform([&] {
        Plan plan{request, imaging_coherent_lines_role_drawing};
        const auto content = plan.picture(scheduling_format_rgba16_float);
        const auto picture = plan.supplied(imaging_coherent_lines_role_picture);
        const auto given = plan.supplied(imaging_coherent_lines_role_form, standing_whole(any_size(plan.picture(scheduling_format_any))));
        const auto along = given != Resource::none ? given : form(plan, {{.picture = picture}}, content, lines.structure);
        const Record record{lines};
        const auto response = plan.run({.function = "imaging_line_response"},
            content,
            {.resources = {picture, along},
                .records = {record},
                .reach = {around(texels(imaging_line_surround_reach * lines.width * (1.0F + 1.0F / static_cast<float>(imaging_line_profile_taps)) + 2.0F)), Reach{}}});
        plan.output({.function = "imaging_line_joined"},
            as_role(imaging_coherent_lines_role_drawing, plan.picture(scheduling_format_any)),
            {.resources = {picture, response}, .records = {record}, .reach = {Reach{}, around(texels(lines.width * lines.coherence + 1.0F))}});
        return plan;
    });
}

// --- [CONTOURS]

auto carried(const imaging_contours& contours, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    constexpr double longest = std::numeric_limits<std::int16_t>::max();
    const auto strokes = borrowed(contours.strokes, contours.stroke_count);
    const auto marks = borrowed(contours.marks, contours.mark_count);
    const auto marked = std::ranges::fold_left(strokes | std::views::transform(&imaging_contour_stroke::marks), 0UZ, std::plus{});
    const auto followed = std::ranges::fold_left(strokes | std::views::transform([](const auto& stroke) static { return fields_of(stroke.fields).header.pictures; }), 0UZ, std::plus{});
    const auto drawable = [&](const imaging_contour_stroke& stroke, std::uint32_t row) {
        const auto& line = stroke.line;
        const bool spaced = line.wobble > 0.0F || line.breaks > 0.0F;
        return every(entry_within_limits<&imaging_contours::strokes>(stroke, row),
            within("strokes.marks", stroke.marks, 1.0, guides, row),
            within("strokes.line.meters", line.meters, 0.0, includes(request.held, imaging_contour_role_depth) ? greatest_finite : 0.0, row),
            within("strokes.line.spacing", line.spacing, spaced ? least_normal : 0.0, greatest_finite, row));
    };
    const auto guided = [&](const imaging_contour_mark& mark, std::uint32_t row) {
        const auto least = mark.kind == imaging_contour_kind_mask ? -greatest_finite : 0.0;
        const auto most = mark.kind == imaging_contour_kind_crease ? std::numbers::pi : greatest_finite;
        return every(supplies(request, imaging_contour_role_guide + row - 1U, "marks", true, row),
            within("marks.kind", mark.kind, 0, contour_kinds - 1UZ, row),
            within("marks.limit", mark.limit, least, most, row));
    };
    return every(sized(request, longest),
        inside_whole(contours.sheet, request),
        within("stroke_count", contours.stroke_count, 1.0, guides),
        within("mark_count", contours.mark_count, marked, marked),
        within("marks", marked + followed, 1.0, guides),
        within_limits(contours, contours.sheet.kept, contours.sheet.widest))
        .and_then([&] { return each_row(strokes, drawable); })
        .and_then([&] { return each_row(marks, guided); });
}

auto line_reach(const imaging_contour_stroke& stroke, float widest) -> std::optional<Line_reach> {
    constexpr auto noisiest = 1.5F;
    constexpr auto beside = 3.0F;
    const bool follows = stroke.fields != nullptr;
    const auto width = follows ? widest : stroke.line.width;
    const auto stray = noisiest * (follows ? widest : stroke.line.wobble) + 1.0F;
    return follows && widest <= 0.0F ? std::nullopt : std::optional{Line_reach{.stray = texels(stray), .site = texels(width + beside)}};
}

auto searched(Plan& plan, std::span<const imaging_contour_mark> marks, Resource depth, const Drawn& held, std::uint32_t stroke, bool orthographic) -> Resource {
    struct Turn {
        std::array<float, contour_kinds> limits{};
        std::array<Resource, contour_kinds> pictures{};
    };

    std::array<Turn, guides> turns{};
    std::array<std::size_t, contour_kinds> counts{};
    std::ranges::for_each(std::views::enumerate(marks), [&](const auto& entry) {
        const auto& [at, mark] = entry;
        auto& turn = turns[counts[mark.kind]++];
        turn.limits[mark.kind] = mark.limit;
        turn.pictures[mark.kind] = plan.supplied(imaging_contour_role_guide + held.mark + static_cast<std::uint32_t>(at));
    });
    return std::ranges::fold_left(std::span{turns}.first(std::ranges::max(counts)), held.marks, [&](Resource prior, const Turn& turn) {
        const imaging_contour_search search{
            .light = turn.limits[imaging_contour_kind_mask],
            .crease = std::cos(turn.limits[imaging_contour_kind_crease]),
            .bend = turn.limits[imaging_contour_kind_silhouette],
            .orthographic = orthographic,
            .stroke = stroke + 1U
        };
        return plan.run({.function = "imaging_contour_marks"},
            plan.picture(scheduling_format_rgba32_float),
            {.resources = {std::from_range, std::views::concat(std::array{depth, prior}, turn.pictures)},
                .records = {Record{search}},
                .reach = {around(1U), Reach{}, Reach{}, around(1U), around(1U), around(1U), around(1U), around(2U)}});
    });
}

auto drawn(const imaging_contours& contours, const scheduling_request& request) -> Plan {
    Plan plan{request, imaging_contour_role_drawing};
    const auto strokes = borrowed(contours.strokes, contours.stroke_count);
    const auto first_picture = std::uint32_t{imaging_contour_role_guide} + static_cast<std::uint32_t>(contours.mark_count);
    const auto depth = plan.supplied(imaging_contour_role_depth);
    const auto under = plan.supplied(imaging_contour_role_under);
    const auto over = [&](const Drawn& held, std::uint32_t index) {
        const auto& stroke = strokes[index];
        const bool last = index + 1U == strokes.size();
        const auto own = borrowed(contours.marks, contours.mark_count).subspan(held.mark, stroke.marks);
        const bool sided = std::ranges::any_of(own, [](const imaging_contour_mark& mark) static { return mark.kind != imaging_contour_kind_mask; });
        const auto marks = searched(plan, own, depth, held, index, contours.sheet.lens.kind == shading_camera_projection_orthographic);
        auto sought = texels_above(0U);
        sought.second = sided ? 0b0010U : 0U;
        const auto reach = line_reach(stroke, contours.sheet.widest);
        const auto nearest = Nearest_sites::of(plan, sought, marks, request.width, request.height, {}, reach.transform([](Line_reach line) static { return line.site; }));
        const auto labels = nearest.labels(plan, plan.picture(scheduling_format_rgba16_unorm));
        const auto fields = fields_of(stroke.fields);
        auto sheet = contours.sheet;
        sheet.paper = last ? contours.sheet.paper : packed_float4{};
        sheet.widest = stroke.fields != nullptr ? contours.sheet.widest : 0.0F;
        sheet.whole = whole_of(sheet, request);
        const auto layer = plan.run({.function = "imaging_contour_drawn"},
            plan.picture(last ? scheduling_format_any : scheduling_format_rgba16_float),
            {.resources = {labels, marks, held.layer, last ? under : Resource::none},
                .records = {Record{stroke.line}, Record{sheet}, Record{fields}},
                .constants = {fields.form(), fields.kinds()},
                .handles = fields.handles(plan, held.picture, 2U),
                .reach = reach ? std::vector{around(reach->stray), around(std::saturating_add(reach->stray, reach->site)), Reach{}, Reach{}} : std::vector<Reach>{}});
        return Drawn{.marks = marks, .layer = layer, .mark = held.mark + stroke.marks, .picture = held.picture + fields.header.pictures};
    };
    plan.deliver(imaging_contour_role_drawing, std::ranges::fold_left(std::views::indices(static_cast<std::uint32_t>(strokes.size())), Drawn{.picture = first_picture}, over).layer);
    return plan;
}

}

// --- [INTERFACE]

SCHEDULING_PLAN(imaging_edge_trace, imaging_edge_trace, trace)

SCHEDULING_PLAN(imaging_coherent_lines, imaging_coherent_lines, lines)

SCHEDULING_PLAN(imaging_edge_matte, imaging_edge_matte, edge)

SCHEDULING_PLAN(imaging_sharpening, imaging_adaptive_sharpen, sharpening)

extern "C" auto imaging_contours_plan(const imaging_contours* contours, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return carried(*contours, *request).transform([&] { return drawn(*contours, *request); }); }, storage, size, refusal);
}

}
