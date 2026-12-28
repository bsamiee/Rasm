#include "mosaics.h"

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <ranges>
#include <utility>

#include "graphics/imaging/analysis/stripes.h"
#include "graphics/imaging/analysis/stripes.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/kernel.h"
#include "graphics/shading/textures.h"
#include "sites.hxx"

namespace graphics::imaging {

namespace {

using scheduling::any_size;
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

// --- [TYPES] ---------------------------------------------------------------------------

struct Mosaic_layout {
    imaging_mosaic work;
    scheduling_resource image;
    scheduling_resource whole;
    Resource picture;
    float height;

    auto standing(std::uint32_t role, Plan& plan) const -> Resource { return plan.supplied(role, any_size(standing_whole(image))); }
};

struct Mosaic_pieces {
    Resource pieces;
    Resource edges;
    scheduling_resource table;
    Resource tesserae{};
    Resource contours{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto colors_of(std::uint32_t width, std::uint32_t height) -> scheduling_resource { return as_role(imaging_mosaic_role_colors, standing_whole(plane(scheduling_format_rgba16_float, width, height))); }

auto numbered_colors(const imaging_mosaic& work) -> scheduling_resource {
    const auto width = std::clamp(work.numbers, 1U, numbers_across);
    return colors_of(width, (work.numbers + width - 1U) / width);
}

auto pieces_of(const scheduling_resource& image) -> std::array<scheduling_resource, 2> {
    return {
        as_role(imaging_mosaic_role_pieces, plane(scheduling_format_r32_uint, image.extent[0], image.extent[1])),
        as_role(imaging_mosaic_role_edges, plane(scheduling_format_rgba16_float, image.extent[0], image.extent[1]))
    };
}

// --- [ARRANGEMENTS]

auto latticed(Plan& plan, Mosaic_layout layout) -> Mosaic_pieces {
    constexpr auto margins = 2U * imaging_mosaic_margin;
    auto& texels = layout.work.texels;
    texels = counted_cells(texels, layout.work.whole, layout.height * layout.work.proportion, layout.height);
    const auto laid = plan.run({.function = "imaging_mosaic_lattice"}, pieces_of(layout.image), {.records = {Record{layout.work}}});
    return {.pieces = laid[0], .edges = laid[1], .table = colors_of(texels.x + margins, texels.y + margins)};
}

auto tessellated(Plan& plan, const Mosaic_layout& layout) -> Mosaic_pieces {
    const auto& work = layout.work;
    const Record record{work};
    const Site_work laying{
        .whole = layout.whole,
        .rows = work.rows,
        .course = work.course,
        .detailed = work.detailed,
        .height = layout.height,
        .proportion = work.proportion,
        .pointed = work.arrangement == imaging_mosaic_arrangement_points,
        .roles = {.table = imaging_mosaic_role_tesserae, .contours = imaging_mosaic_role_contours, .rows = imaging_mosaic_role_rows, .guides = imaging_mosaic_role_guides}
    };
    const auto stated = table_of(work.texels.x, work.texels.y);
    const auto settled = [&](Laid_sites held, Resource points, Resource form, Resource rooms, std::uint32_t round) {
        const auto next = round == work.rounds ? as_role(imaging_mosaic_role_tesserae, held.content) : held.content;
        held.table = plan.run({.function = "imaging_mosaic_settled"}, next, {.resources = {held.table, points, form, rooms}, .records = {record, Record{laying.grid().axes}}});
        return held;
    };
    const auto laid = [&] {
        const auto lead = lead_of(plan, laying, layout.picture);
        const auto form = laying.pointed ? lead.directions : Resource::none;
        const auto pointed = [&] {
            return settled({.table = Resource::none, .content = stated, .contours = lead.contours},
                layout.standing(imaging_mosaic_role_points, plan),
                form,
                plan.scratch(scheduling::buffer(sizeof(Numbered_sum), true)),
                0U);
        };
        const auto along = [&] { return sites_along_rows(plan, laying, lead, plan.supplied(imaging_mosaic_role_detail, layout.whole), work.rounds == 0U); };
        return std::ranges::fold_left(std::views::indices(work.rounds), laying.pointed ? pointed() : along(), [&](const Laid_sites& held, std::uint32_t round) {
            return settled(held, Resource::none, form, rooms_of(plan, laying, held), round + 1U);
        });
    };
    const auto held = [&] { return Laid_sites{.table = plan.supplied(imaging_mosaic_role_tesserae, stated), .content = stated, .contours = layout.standing(imaging_mosaic_role_contours, plan)}; };
    const auto sites = plan.holds(imaging_mosaic_role_tesserae) ? held() : laid();
    const auto pieces = plan.run(
        {.function = "imaging_mosaic_tesserae"}, pieces_of(layout.image), {.resources = {sites.table, owners_of(plan, laying, sites), sites.contours}, .records = {record, Record{laying.ground()}}});
    return {.pieces = pieces[0], .edges = pieces[1], .table = colors_of(sites.content.extent[0], sites.content.extent[1]), .tesserae = sites.table, .contours = sites.contours};
}

auto leaded(Plan& plan, const Mosaic_layout& layout) -> Mosaic_pieces {
    const auto& work = layout.work;
    const auto& leading = work.leading;
    const auto [width, height] = work.texels.x != 0U && work.texels.y != 0U ? work.texels : work.whole;
    const auto continued = [](std::uint32_t repeats) static { return repeats != 0U ? shading_texture_wrap_periodic : shading_texture_wrap_clamp; };
    const auto regions = standing_whole(plane(scheduling_format_any, width, height));
    const auto drawing = plan.supplied(imaging_mosaic_role_drawing, regions);
    const Record record{work};
    const auto outlines = plan.run({.function = "imaging_mosaic_outlines"},
        standing_whole(plane(scheduling_format_rgba16_float, width, height)),
        {.resources = {drawing, plan.supplied(imaging_mosaic_role_distances, regions)}, .records = {record}});
    const auto contours = plan.delivered(imaging_mosaic_role_contours, traced(plan, outlines, width, height, continued(leading.across), continued(leading.down)));
    const auto laid = plan.run({.function = "imaging_mosaic_drawing"}, pieces_of(layout.image), {.resources = {drawing, contours}, .records = {record}});
    return {.pieces = laid[0], .edges = laid[1], .table = numbered_colors(work)};
}

auto laid_out(Plan& plan, const Mosaic_layout& layout) -> Mosaic_pieces {
    const auto supplied = [&] {
        const auto [pieces, edges] = pieces_of(layout.image);
        return Mosaic_pieces{.pieces = plan.supplied(imaging_mosaic_role_pieces, pieces), .edges = plan.supplied(imaging_mosaic_role_edges, edges), .table = numbered_colors(layout.work)};
    };
    const auto arranged = [&] {
        switch (layout.work.arrangement) {
        case imaging_mosaic_arrangement_lattice:
            return latticed(plan, layout);
        case imaging_mosaic_arrangement_rows:
        case imaging_mosaic_arrangement_points:
            return tessellated(plan, layout);
        case imaging_mosaic_arrangement_drawing:
            return leaded(plan, layout);
        }
        return Mosaic_pieces{};
    };
    return plan.holds(imaging_mosaic_role_pieces) ? supplied() : arranged();
}

// --- [PLAN]

auto carried(const imaging_mosaic& work, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    constexpr double widest = std::numeric_limits<std::uint16_t>::max();
    const bool brought = includes(request.held, imaging_mosaic_role_pieces);
    const bool stood = includes(request.held, imaging_mosaic_role_tesserae);
    const bool part = work.whole.x != request.width || work.whole.y != request.height;
    const bool measured = !brought && work.arrangement != imaging_mosaic_arrangement_drawing;
    const bool cuts = measured && work.arrangement != imaging_mosaic_arrangement_lattice;
    const bool pointed = cuts && work.arrangement == imaging_mosaic_arrangement_points && !stood;
    const double pixel = 1.0 / std::max(std::min(work.whole.x, work.whole.y), 1U);
    return every(lies_in_whole(work, request, imaging_mosaic_role_guides),
        supplies(request, imaging_mosaic_role_picture, "picture"),
        supplies(request, imaging_mosaic_role_edges, "edges", brought),
        supplies(request, imaging_mosaic_role_colors, "colors", part),
        supplies(request, imaging_mosaic_role_tesserae, "tesserae", part && cuts),
        supplies(request, imaging_mosaic_role_drawing, "drawing", !brought && !measured),
        supplies(request, imaging_mosaic_role_points, "points", pointed),
        within("numbers", work.numbers, measured ? 0.0 : 1.0, double{numbers_across} * double{shading_grid_longest_side}),
        within("texels", std::min(work.texels.x, work.texels.y), pointed || (cuts && stood) ? 1.0 : 0.0, widest),
        within("size", measured ? double{work.size} : pixel, pixel, scheduling::greatest_finite),
        within_limits(work, work.rounds, work.fitting, work.detailed),
        measured ? within_limits(work, work.size, work.proportion) : std::expected<void, scheduling_refusal>{},
        cuts ? within_limits(work, work.rows) : std::expected<void, scheduling_refusal>{});
}

auto planned(const imaging_mosaic& work, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    Plan plan{request, imaging_mosaic_role_shown};
    return carried(work, request).transform([&] {
        const auto image = plan.picture(scheduling_format_any);
        const Mosaic_layout layout{
            .work = work,
            .image = image,
            .whole = plane(scheduling_format_any, work.whole.x, work.whole.y),
            .picture = plan.supplied(imaging_mosaic_role_picture, image),
            .height = static_cast<float>(std::min(work.whole.x, work.whole.y)) * work.size
        };
        const auto laid = laid_out(plan, layout);
        const Record record{work};
        const auto sums = numbered_sums(plan, layout.picture, laid.pieces, pixels_of(image, laid.table.extent[0] * laid.table.extent[1]), false);
        const auto colors = plan.run({.function = "imaging_mosaic_colors"},
            laid.table,
            {.resources = {layout.standing(imaging_mosaic_role_glasses, plan), layout.standing(imaging_mosaic_role_borders, plan), laid.tesserae, laid.contours, sums}, .records = {record}});
        const auto wanted = [&](imaging_mosaic_role role, scheduling_format format) { return plan.wants(role) ? as_role(role, plan.picture(format)) : scheduling_resource{}; };
        plan.output({.function = "imaging_mosaic"},
            std::array{wanted(imaging_mosaic_role_shown, scheduling_format_any), wanted(imaging_mosaic_role_surface, scheduling_format_rgba16_float)},
            {.resources = {layout.picture, laid.pieces, laid.edges, colors, laid.tesserae}, .records = {record}, .reach = {Reach{}, Reach{}, Reach{}, Reach{}, Reach{}}});
        return std::move(plan);
    });
}

}

// --- [INTERFACE]

extern "C" auto imaging_mosaic_plan(const imaging_mosaic* mosaic, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(placed(*mosaic, *request), *request); }, storage, size, refusal);
}

}
