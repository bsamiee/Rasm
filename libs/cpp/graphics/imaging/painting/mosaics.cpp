#include "mosaics.h"

#include <algorithm>
#include <array>
#include <cstdint>
#include <expected>
#include <limits>
#include <ranges>
#include <utility>

#include "graphics/imaging/analysis/stripes.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/kernel.h"
#include "graphics/shading/textures.h"
#include "sites.hxx"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::every;
using scheduling::includes;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Reach;
using scheduling::Record;
using scheduling::Resource;
using scheduling::standing_whole;
using scheduling::supplies;
using scheduling::within;
using scheduling::within_limits;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto numbers_across = 4096U;
constexpr auto any_table = standing_whole(plane(scheduling_format_any, 0U, 0U));

// --- [TYPES] ---------------------------------------------------------------------------

struct Mosaic_pieces {
    Resource pieces{};
    Resource edges{};
    scheduling_resource table{};
    Resource tesserae{};
    Resource contours{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto colors_of(std::uint32_t width, std::uint32_t height) -> scheduling_resource { return as_role(imaging_mosaic_role_colors, standing_whole(plane(scheduling_format_rgba16_float, width, height))); }

auto pieces_of(const Plan& plan) -> std::array<scheduling_resource, 2> {
    return {as_role(imaging_mosaic_role_pieces, plan.picture(scheduling_format_r32_uint)), as_role(imaging_mosaic_role_edges, plan.picture(scheduling_format_rgba16_float))};
}

// --- [ARRANGEMENTS]

auto tessellated(Plan& plan, const imaging_mosaic& work, Resource picture, float height) -> Mosaic_pieces {
    const Record record{work};
    const Site_work laying{
        .whole = plane(scheduling_format_any, work.whole.x, work.whole.y),
        .rows = work.rows,
        .course = work.course,
        .detailed = work.detailed,
        .height = height,
        .proportion = work.proportion,
        .pointed = work.arrangement == imaging_mosaic_arrangement_points,
        .roles = {.table = imaging_mosaic_role_tesserae, .contours = imaging_mosaic_role_contours, .rows = imaging_mosaic_role_rows, .guides = imaging_mosaic_role_guides}
    };
    const auto ground = laying.ground();
    const auto farthest = laying.farthest();
    const auto owners = [&](const Laid_sites& sites) { return owners_of(plan, ground, farthest, sites); };
    const auto stated = table_of(work.texels.x, work.texels.y);
    const auto laid = [&] {
        const auto lead = lead_of(plan, laying, picture);
        const auto form = laying.pointed ? lead.directions : Resource::none;
        const Record axes{ground.axes};
        const auto settled = [&](Laid_sites held, Resource points, Resource rooms, std::uint32_t round) {
            const auto next = round == work.rounds ? as_role(imaging_mosaic_role_tesserae, held.content) : held.content;
            held.table = plan.run({.function = "imaging_mosaic_settled"}, next, {.resources = {held.table, points, form, rooms}, .records = {record, axes}});
            return held;
        };
        const auto pointed = [&] {
            const auto points = plan.required(imaging_mosaic_role_points, standing_whole(plane(scheduling_format_any, work.texels.x, work.texels.y)));
            return settled({.content = stated, .contours = lead.contours}, points, plan.scratch(scheduling::buffer(sizeof(Numbered_sum), true)), 0U);
        };
        const auto along = [&] { return sites_along_rows(plan, laying, lead, plan.supplied(imaging_mosaic_role_detail, laying.whole), work.rounds == 0U); };
        const auto first = laying.pointed ? pointed() : along();
        auto cells = ground;
        cells.count = first.content.extent[0] * first.content.extent[1];
        return std::ranges::fold_left(std::views::indices(work.rounds), first, [&](const Laid_sites& held, std::uint32_t round) {
            return settled(held, Resource::none, numbered_sums(plan, Resource::none, owners(held), cells, true), round + 1U);
        });
    };
    const auto held = [&] { return Laid_sites{.content = stated, .table = plan.required(imaging_mosaic_role_tesserae, stated), .contours = plan.supplied(imaging_mosaic_role_contours, any_table)}; };
    const auto sites = plan.holds(imaging_mosaic_role_tesserae) ? held() : laid();
    const auto pieces = plan.run({.function = "imaging_mosaic_tesserae"}, pieces_of(plan), {.resources = {sites.table, owners(sites), sites.contours}, .records = {record, Record{ground}}});
    return {.pieces = pieces[0], .edges = pieces[1], .table = colors_of(sites.content.extent[0], sites.content.extent[1]), .tesserae = sites.table, .contours = sites.contours};
}

auto numbered(Plan& plan, const imaging_mosaic& work) -> Mosaic_pieces {
    const auto columns = std::min(work.numbers, numbers_across);
    const auto table = colors_of(columns, (work.numbers + columns - 1U) / columns);
    const auto outputs = pieces_of(plan);
    const auto supplied = [&] { return Mosaic_pieces{.pieces = plan.required(imaging_mosaic_role_pieces, outputs[0]), .edges = plan.required(imaging_mosaic_role_edges, outputs[1]), .table = table}; };
    const auto leaded = [&] {
        const Record record{work};
        const auto& leading = work.leading;
        const auto [width, height] = work.texels.x != 0U && work.texels.y != 0U ? work.texels : work.whole;
        const auto continued = [](std::uint32_t repeats) static { return repeats != 0U ? shading_texture_wrap_periodic : shading_texture_wrap_clamp; };
        const auto regions = standing_whole(plane(scheduling_format_any, width, height));
        const auto drawing = plan.required(imaging_mosaic_role_drawing, regions);
        const auto outlines = plan.run({.function = "imaging_mosaic_outlines"},
            standing_whole(plane(scheduling_format_rgba16_float, width, height)),
            {.resources = {drawing, plan.supplied(imaging_mosaic_role_distances, regions)}, .records = {record}});
        const auto contours = plan.delivered(imaging_mosaic_role_contours, traced(plan, outlines, width, height, continued(leading.across), continued(leading.down)));
        const auto laid = plan.run({.function = "imaging_mosaic_drawing"}, outputs, {.resources = {drawing, contours}, .records = {record}});
        return Mosaic_pieces{.pieces = laid[0], .edges = laid[1], .table = table};
    };
    return plan.holds(imaging_mosaic_role_pieces) ? supplied() : leaded();
}

auto measured(Plan& plan, const imaging_mosaic& stated, Resource picture) -> Mosaic_pieces {
    const auto height = static_cast<float>(std::min(stated.whole.x, stated.whole.y)) * stated.size;
    const auto latticed = [&] {
        constexpr auto margins = 2U * imaging_mosaic_margin;
        auto work = stated;
        work.texels = counted_cells(work.texels, work.whole, height * work.proportion, height);
        const auto laid = plan.run({.function = "imaging_mosaic_lattice"}, pieces_of(plan), {.records = {Record{work}}});
        return Mosaic_pieces{.pieces = laid[0], .edges = laid[1], .table = colors_of(work.texels.x + margins, work.texels.y + margins)};
    };
    return stated.arrangement == imaging_mosaic_arrangement_lattice ? latticed() : tessellated(plan, stated, picture, height);
}

// --- [PLAN]

auto carried(const imaging_mosaic& work, const scheduling_request& request, bool arranged) -> std::expected<void, scheduling_refusal> {
    const bool brought = includes(request.held, imaging_mosaic_role_pieces);
    const bool stood = includes(request.held, imaging_mosaic_role_tesserae);
    const bool part = work.whole.x != request.width || work.whole.y != request.height;
    const bool cuts = arranged && work.arrangement != imaging_mosaic_arrangement_lattice;
    const bool pointed = cuts && work.arrangement == imaging_mosaic_arrangement_points && !stood;
    const double least = pointed || (cuts && stood) ? 1.0 : 0.0;
    constexpr double widest = std::numeric_limits<std::uint16_t>::max();
    const double pixel = 1.0 / std::max(std::min(work.whole.x, work.whole.y), 1U);
    return every(lies_in_whole(work, request, imaging_mosaic_role_guides),
        supplies(request, imaging_mosaic_role_picture, "picture"),
        supplies(request, imaging_mosaic_role_edges, "edges", brought),
        supplies(request, imaging_mosaic_role_colors, "colors", part),
        supplies(request, imaging_mosaic_role_tesserae, "tesserae", part && cuts),
        supplies(request, imaging_mosaic_role_drawing, "drawing", !brought && !arranged),
        supplies(request, imaging_mosaic_role_points, "points", pointed),
        within("numbers", work.numbers, arranged ? 0.0 : 1.0, double{numbers_across} * double{shading_grid_longest_side}),
        within("texels.x", work.texels.x, least, widest),
        within("texels.y", work.texels.y, least, widest),
        within("size", arranged ? double{work.size} : pixel, pixel, scheduling::greatest_finite),
        within_limits(work, work.rounds, work.fitting, work.detailed),
        arranged ? within_limits(work, work.size, work.proportion) : std::expected<void, scheduling_refusal>{},
        cuts ? within_limits(work, work.rows) : std::expected<void, scheduling_refusal>{});
}

auto planned(const imaging_mosaic& stated, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    auto work = placed(stated, request);
    Plan plan{request, imaging_mosaic_role_shown};
    const bool arranged = !plan.holds(imaging_mosaic_role_pieces) && work.arrangement != imaging_mosaic_arrangement_drawing;
    return carried(work, request, arranged).transform([&] {
        const auto image = plan.picture(scheduling_format_any);
        const auto picture = plan.required(imaging_mosaic_role_picture, image);
        const auto laid = arranged ? measured(plan, work, picture) : numbered(plan, work);
        work.numbers = arranged ? laid.table.extent[0] * laid.table.extent[1] : work.numbers;
        const Record record{work};
        const auto mixed = [&] {
            const auto sums = numbered_sums(plan, picture, laid.pieces, pixels_of(image, work.numbers), false);
            return plan.run({.function = "imaging_mosaic_colors"},
                laid.table,
                {.resources = {plan.supplied(imaging_mosaic_role_glasses, any_table), plan.supplied(imaging_mosaic_role_borders, any_table), laid.tesserae, laid.contours, sums}, .records = {record}});
        };
        const auto colors = plan.holds(imaging_mosaic_role_colors) ? plan.required(imaging_mosaic_role_colors, laid.table) : mixed();
        const auto wanted = [&](imaging_mosaic_role role, scheduling_format format) { return plan.wants(role) ? as_role(role, plan.picture(format)) : scheduling_resource{}; };
        plan.output({.function = "imaging_mosaic"},
            std::array{wanted(imaging_mosaic_role_shown, scheduling_format_any), wanted(imaging_mosaic_role_surface, scheduling_format_rgba16_float)},
            {.resources = {picture, laid.pieces, laid.edges, colors, laid.tesserae}, .records = {record}, .reach = {Reach{}}});
        return std::move(plan);
    });
}

}

// --- [INTERFACE]

SCHEDULING_PLAN(imaging_mosaic, imaging_mosaic, mosaic)

}
