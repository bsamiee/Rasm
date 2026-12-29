#include "glyphs.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <utility>
#include <vector>

#include "graphics/imaging/analysis/stripes.h"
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
using scheduling::standing_whole;
using scheduling::supplies;
using scheduling::within;
using scheduling::within_limits;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto any_table = standing_whole(plane(scheduling_format_any, 0U, 0U));

// --- [TYPES] ---------------------------------------------------------------------------

struct Celled {
    std::uint32_t columns{};
    std::uint32_t rows{};
    Laid_sites sites{};
    Resource owners{};
    Site_ground ground{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto stands_on_rows(const imaging_glyph_page& page, const scheduling_request& request) -> bool {
    const auto guided = [&](imaging_guide guide) { return includes(request.held, std::uint32_t{imaging_glyph_role_guides} + guide); };
    return page.course.following > 0.0F || page.rows.finest > 1.0F || page.course.contrast > 0.0F || guided(imaging_guide_outlines) || guided(imaging_guide_motion)
           || includes(request.wanted, imaging_glyph_role_cells) || includes(request.wanted, imaging_glyph_role_rows) || includes(request.wanted, imaging_glyph_role_places);
}

auto lined(Plan& plan, const imaging_glyph_page& page, Resource picture, float height) -> Celled {
    const Site_work work{
        .whole = plane(scheduling_format_any, page.whole.x, page.whole.y),
        .rows = page.rows,
        .course = page.course,
        .detailed = {},
        .height = height,
        .proportion = page.aspect,
        .pointed = false,
        .roles = {.table = imaging_glyph_role_cells, .contours = imaging_glyph_role_contours, .rows = imaging_glyph_role_rows, .guides = imaging_glyph_role_guides}
    };
    const auto held = [&] {
        const auto table = table_of(page.texels.x, page.texels.y);
        return Laid_sites{.content = table, .table = plan.supplied(imaging_glyph_role_cells, table), .contours = plan.supplied(imaging_glyph_role_contours, any_table)};
    };
    const auto laid = [&] { return sites_along_rows(plan, work, lead_of(plan, work, picture), plan.supplied(imaging_glyph_role_detail, work.whole), true); };
    const auto sites = plan.holds(imaging_glyph_role_cells) ? held() : laid();
    return {.columns = sites.content.extent[0], .rows = sites.content.extent[1], .sites = sites, .owners = owners_of(plan, work, sites), .ground = work.ground()};
}

auto places_along(Plan& plan, const imaging_glyph_page& page, const Celled& celled) -> Resource {
    const auto table = [&](scheduling_format format) { return standing_whole(plane(format, celled.columns, celled.rows)); };
    const auto kept = plan.kept(2U, as_role(imaging_glyph_role_places, table(scheduling_format_rg32_uint)));
    const auto cells = celled.columns * celled.rows;
    const auto links = plan.run({.function = "imaging_glyph_links"},
        std::array{table(scheduling_format_rg32_uint), scheduling::ranks(cells)},
        {.resources = {celled.sites.table, celled.owners, celled.sites.contours, kept.previous, plan.supplied(std::uint32_t{imaging_glyph_role_guides} + imaging_guide_motion, any_table)},
            .records = {Record{page}, Record{celled.ground}}});
    const auto ranked = scheduling::ranked(plan, links[1], cells, scheduling::grouped(plan, cells, scheduling_group_threads, Resource::none));
    const auto numbers = cells + 1U;
    auto counted = scheduling::counts(numbers);
    counted.zeroed = 1U;
    const auto heads = plan.scratch(counted);
    const auto lengths = plan.scratch(counted);
    const auto over = [&](const char* function) { return scheduling_pass{.function = function, .grid = {celled.columns, celled.rows, 1U}, .cut = scheduling_axis_flags_all}; };
    plan.update(over("imaging_glyph_heads"), heads, {.resources = {links[0], ranked}, .records = {Record{page}}});
    plan.update(over("imaging_glyph_lengths"), lengths, {.resources = {links[0], ranked, kept.previous, heads}});
    plan.update(over("imaging_glyph_places"), kept.next, {.resources = {links[0], ranked, celled.sites.table, scheduling::summed(plan, lengths, numbers), heads}}, scheduling_access_written);
    return kept.next;
}

auto carried(const imaging_glyph_page& page, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    const bool part = page.whole.x != request.width || page.whole.y != request.height;
    const bool stood = includes(request.held, imaging_glyph_role_cells);
    const bool reads = includes(request.held, imaging_glyph_role_text);
    const double pixel = 1.0 / std::max(std::min(page.whole.x, page.whole.y), 1U);
    return every(lies_in_whole(page, request, imaging_glyph_role_guides),
        supplies(request, imaging_glyph_role_picture, "picture"),
        supplies(request, imaging_glyph_role_sheet, "sheet"),
        supplies(request, imaging_glyph_role_choices, "choices", part),
        supplies(request, imaging_glyph_role_inks, "inks", part),
        supplies(request, imaging_glyph_role_cells, "cells", part && stands_on_rows(page, request)),
        within("texels", std::min(page.texels.x, page.texels.y), stood ? 1.0 : 0.0, shading_grid_longest_side),
        within("size", page.size, pixel, scheduling::greatest_finite),
        within("side", page.side, 1.0, imaging_glyph_side),
        within("count", page.count, 1.0, shading_grid_longest_side),
        within("weights", page.weights, 0.0, page.count),
        within("letters", page.letters, reads ? 1.0 : 0.0, double{shading_grid_longest_side} * double{shading_grid_longest_side}),
        within_limits(page, page.size, page.aspect, page.areas),
        !stood && (stands_on_rows(page, request) || page.rows.stagger != 0.0F || page.rows.turn != 0.0F) ? within_limits(page, page.rows) : std::expected<void, scheduling_refusal>{});
}

auto planned(const imaging_glyph_page& page, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    Plan plan{request, imaging_glyph_role_shown};
    return carried(page, request).transform([&] {
        const Record record{page};
        const auto image = plan.picture(scheduling_format_any);
        const auto picture = plan.supplied(imaging_glyph_role_picture, image);
        const auto sheet = plan.supplied(imaging_glyph_role_sheet, any_table);
        const auto text = plan.supplied(imaging_glyph_role_text, any_table);
        const auto height = static_cast<float>(std::min(page.whole.x, page.whole.y)) * page.size;
        const bool lines = stands_on_rows(page, request) || plan.holds(imaging_glyph_role_cells);
        const auto [columns, rows] = counted_cells(lines || page.course.hand + page.rows.turn != 0.0F ? shading_kernel_origin{} : page.texels, page.whole, height * page.aspect, height);
        const auto closer = lines ? std::pow(page.rows.finest, std::max(page.rows.crowding.x, page.rows.crowding.y)) : 1.0F;
        const auto divided = [&](std::uint32_t cells, std::uint32_t pixels) {
            const auto stated = cells * page.areas;
            return std::max(stated, std::min(static_cast<std::uint32_t>(std::ceil(closer * static_cast<float>(stated))), pixels));
        };
        const auto parts = resized(plan, picture, image, standing_whole(plane(scheduling_format_rgba16_float, divided(columns, page.whole.x), divided(rows, page.whole.y))));
        const auto covered = static_cast<float>(page.side * page.side) / static_cast<float>(page.areas * page.areas);
        const auto shapes = plan.run({.function = "imaging_glyph_shapes", .weight = covered},
            standing_whole(plane(scheduling_format_rgba16_float, page.count, ((page.areas * page.areas) + 3U) / 4U)),
            {.resources = {sheet}, .records = {record}});
        const auto compared = static_cast<float>(page.count);
        const auto tones =
            plan.run({.function = "imaging_glyph_ranks", .weight = compared}, standing_whole(plane(scheduling_format_rg32_float, page.count, 1U)), {.resources = {shapes}, .records = {record}});
        const auto grid = imaging_glyph_grid(page, page.whole.x, page.whole.y);
        const auto celled = lines ? lined(plan, page, picture, height) : Celled{.columns = grid.x, .rows = grid.y};
        const bool follows = text != Resource::none && celled.owners != Resource::none && !plan.holds(imaging_glyph_role_choices);
        const auto places = follows ? places_along(plan, page, celled) : Resource::none;
        const std::array outputs{
            as_role(imaging_glyph_role_choices, standing_whole(plane(scheduling_format_rgba32_float, celled.columns, celled.rows))),
            as_role(imaging_glyph_role_inks, standing_whole(plane(scheduling_format_rgba16_float, celled.columns, celled.rows)))
        };
        const auto chosen = plan.run({.function = "imaging_glyph_choices", .weight = page.shaping > 0.0F ? compared : 1.0F},
            outputs,
            {.resources = {parts, shapes, tones, celled.sites.table, text, places}, .records = {record}});
        std::vector drawn{picture, sheet, chosen[0], chosen[1], celled.sites.table, celled.owners, celled.sites.contours};
        const std::vector reach(drawn.size(), Reach{});
        plan.output({.function = "imaging_glyph_tiles"}, as_role(imaging_glyph_role_shown, image), {.resources = std::move(drawn), .records = {record, Record{celled.ground}}, .reach = reach});
        return std::move(plan);
    });
}

}

extern "C" auto imaging_glyph_plan(const imaging_glyph_page* page, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(placed(*page, *request), *request); }, storage, size, refusal);
}

}
