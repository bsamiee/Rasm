#include "glyphs.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <expected>
#include <utility>

#include "graphics/imaging/analysis/stripes.h"
#include "graphics/imaging/analysis/stripes.hxx"
#include "graphics/imaging/analysis/structure_tensor.h"
#include "graphics/imaging/filters/resizing.hxx"
#include "graphics/scheduling/ordering.h"
#include "graphics/scheduling/ordering.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/kernel.h"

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
using scheduling::role_mask;
using scheduling::supplies;
using scheduling::within;
using scheduling::within_limits;

// --- [TYPES] ---------------------------------------------------------------------------

struct Celled {
    Laid_sites sites{};
    Resource owners{};
    Site_ground ground{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto whole_plane(scheduling_format format = scheduling_format_any, std::uint32_t width = 0U, std::uint32_t height = 0U) -> scheduling_resource {
    return scheduling::standing_whole(plane(format, width, height));
}

auto stands_on_rows(const imaging_glyph_page& page, const scheduling_request& request) -> bool {
    return page.course.following > 0.0F || page.rows.finest > 1.0F || page.course.contrast > 0.0F
           || (request.held & role_mask(std::uint32_t{imaging_glyph_role_guides} + imaging_guide_outlines, std::uint32_t{imaging_glyph_role_guides} + imaging_guide_motion)) != 0U
           || (request.wanted & role_mask(imaging_glyph_role_cells, imaging_glyph_role_rows, imaging_glyph_role_places)) != 0U;
}

auto lined(Plan& plan, const imaging_glyph_page& page, Resource picture, float height) -> Celled {
    const auto work = Site_work::of(page,
        height,
        page.aspect,
        {.table = imaging_glyph_role_cells, .contours = imaging_glyph_role_contours, .rows = imaging_glyph_role_rows, .guides = imaging_glyph_role_guides, .detail = imaging_glyph_role_detail});
    const auto sites = work.sites(plan, picture, [&](const Rows_lead& lead) { return work.along(plan, lead); });
    return {.sites = sites, .owners = work.owners(plan, sites), .ground = work.ground};
}

auto places_along(Plan& plan, const imaging_glyph_page& page, const Celled& celled) -> Resource {
    const auto table = celled.sites.plane(scheduling_format_rg32_uint);
    const auto& [columns, rows, _] = table.extent;
    const auto kept = plan.kept(2U, as_role(imaging_glyph_role_places, table));
    const auto cells = columns * rows;
    const auto links = plan.run({.function = "imaging_glyph_links"},
        std::array{table, scheduling::ranks(cells)},
        {.resources = {celled.sites.table, celled.owners, celled.sites.contours, kept.previous, plan.supplied(std::uint32_t{imaging_glyph_role_guides} + imaging_guide_motion, whole_plane())},
            .records = {Record{page}, Record{celled.ground}}});
    const auto ranked = scheduling::ranked(plan, links[1], cells, scheduling::grouped(plan, cells, scheduling_group_threads, Resource::none));
    const auto numbers = cells + 1U;
    const auto counted = scheduling::counts(numbers, true);
    const auto heads = plan.scratch(counted);
    const auto lengths = plan.scratch(counted);
    const auto over = [&](const char* function) { return scheduling_pass{.function = function, .grid = {columns, rows, 1U}, .cut = scheduling_axis_flags_all}; };
    plan.update(over("imaging_glyph_heads"), heads, {.resources = {links[0], ranked}, .records = {Record{page}}});
    plan.update(over("imaging_glyph_lengths"), lengths, {.resources = {links[0], ranked, kept.previous, heads}});
    plan.update(over("imaging_glyph_places"), kept.next, {.resources = {links[0], ranked, celled.sites.table, scheduling::summed(plan, lengths, numbers), heads}}, scheduling_access_written);
    return kept.next;
}

auto carried(const imaging_glyph_page& page, const scheduling_request& request, bool on_rows) -> std::expected<void, scheduling_refusal> {
    const bool part = page.whole.x != request.width || page.whole.y != request.height;
    const bool stood = includes(request.held, imaging_glyph_role_cells);
    const bool reads = includes(request.held, imaging_glyph_role_text);
    const double pixel = 1.0 / std::max(std::min(page.whole.x, page.whole.y), 1U);
    return every(lies_in_whole(page, request, imaging_glyph_role_guides),
        supplies(request, imaging_glyph_role_picture, "picture"),
        supplies(request, imaging_glyph_role_sheet, "sheet"),
        supplies(request, imaging_glyph_role_choices, "choices", part),
        supplies(request, imaging_glyph_role_inks, "inks", part),
        supplies(request, imaging_glyph_role_cells, "cells", part && on_rows),
        within("texels.x", page.texels.x, stood ? 1.0 : 0.0, shading_grid_longest_side),
        within("texels.y", page.texels.y, stood ? 1.0 : 0.0, shading_grid_longest_side),
        within("size", page.size, pixel, scheduling::greatest_finite),
        within("side", page.side, 1.0, imaging_glyph_side),
        within("count", page.count, 1.0, shading_grid_longest_side),
        within("weights", page.weights, 0.0, page.count),
        within("letters", page.letters, reads ? 1.0 : 0.0, double{shading_grid_longest_side} * double{shading_grid_longest_side}),
        within("coloring", page.coloring, imaging_glyph_coloring_input, imaging_glyph_coloring_per_cell),
        within_limits(page, page.size, page.aspect, page.areas, page.inking, page.covering, page.saturation, page.jitter, page.shaping, page.evenness, page.follow, page.course),
        stood || on_rows || page.rows.stagger != 0.0F || page.rows.turn != 0.0F ? within_limits(page, page.rows) : std::expected<void, scheduling_refusal>{});
}

auto planned(const imaging_glyph_page& stated, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto page = placed(stated, request);
    const bool on_rows = stands_on_rows(page, request);
    Plan plan{request, imaging_glyph_role_shown};
    return carried(page, request, on_rows).transform([&] {
        const Record record{page};
        const auto image = plan.picture();
        const auto picture = plan.supplied(imaging_glyph_role_picture, image);
        const auto sheet = plan.supplied(imaging_glyph_role_sheet, whole_plane());
        const auto text = plan.supplied(imaging_glyph_role_text, whole_plane());
        const auto height = static_cast<float>(std::min(page.whole.x, page.whole.y)) * page.size;
        const bool lines = on_rows || plan.holds(imaging_glyph_role_cells);
        const auto [columns, rows] = counted_cells(lines || page.course.hand + page.rows.turn != 0.0F ? shading_kernel_origin{} : page.texels, page.whole, height * page.aspect, height);
        const auto closer = lines ? std::pow(page.rows.finest, std::max(page.rows.crowding.x, page.rows.crowding.y)) : 1.0F;
        const auto divided = [&](std::uint32_t cells, std::uint32_t pixels) {
            const auto stated_cells = cells * page.areas;
            return std::max(stated_cells, std::min(static_cast<std::uint32_t>(std::ceil(closer * static_cast<float>(stated_cells))), pixels));
        };
        const auto parts = resized(plan, picture, image, whole_plane(scheduling_format_rgba16_float, divided(columns, page.whole.x), divided(rows, page.whole.y)));
        const auto covered = static_cast<float>(page.side * page.side) / static_cast<float>(page.areas * page.areas);
        const auto shapes = plan.run({.function = "imaging_glyph_shapes", .weight = covered},
            whole_plane(scheduling_format_rgba16_float, page.count, ((page.areas * page.areas) + 3U) / 4U),
            {.resources = {sheet}, .records = {record}});
        const auto compared = static_cast<float>(page.count);
        const auto tones = plan.run({.function = "imaging_glyph_ranks", .weight = compared}, whole_plane(scheduling_format_rg32_float, page.count, 1U), {.resources = {shapes}, .records = {record}});
        const auto regular = [&] {
            const auto grid = imaging_glyph_grid(page, page.whole.x, page.whole.y);
            return Celled{.sites = {.content = Site_work::table(grid.x, grid.y)}};
        };
        const auto celled = lines ? lined(plan, page, picture, height) : regular();
        const auto places = text != Resource::none && celled.owners != Resource::none && !plan.holds(imaging_glyph_role_choices) ? places_along(plan, page, celled) : Resource::none;
        const auto chosen = plan.run({.function = "imaging_glyph_choices", .weight = page.shaping > 0.0F ? compared : 1.0F},
            std::array{as_role(imaging_glyph_role_choices, celled.sites.plane(scheduling_format_rgba32_float)), as_role(imaging_glyph_role_inks, celled.sites.plane(scheduling_format_rgba16_float))},
            {.resources = {parts, shapes, tones, celled.sites.table, text, places}, .records = {record}});
        plan.output({.function = "imaging_glyph_tiles"},
            as_role(imaging_glyph_role_shown, image),
            {.resources = {picture, sheet, chosen[0], chosen[1], celled.sites.table, celled.owners, celled.sites.contours}, .records = {record, Record{celled.ground}}, .reach = {Reach{}}});
        return std::move(plan);
    });
}

}

SCHEDULING_PLAN(imaging_glyph, imaging_glyph_page, page)

}
