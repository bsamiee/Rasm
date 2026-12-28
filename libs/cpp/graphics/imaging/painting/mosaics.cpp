#include "mosaics.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <ranges>
#include <utility>
#include <vector>

#include "graphics/imaging/analysis/stripes.h"
#include "graphics/imaging/analysis/stripes.hpp"
#include "graphics/imaging/filters/distance_transform.h"
#include "graphics/imaging/filters/distance_transform.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/kernel.h"
#include "graphics/shading/textures.h"
#include "sites.hpp"

namespace graphics::imaging {

namespace {

using scheduling::any_size;
using scheduling::as_role;
using scheduling::every;
using scheduling::includes;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Reach;
using scheduling::Reads;
using scheduling::Record;
using scheduling::Resource;
using scheduling::supplies;
using scheduling::within;
using scheduling::within_limits;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto numbers_across = 4096U;

// --- [TYPES] ---------------------------------------------------------------------------

struct Commission {
    imaging_mosaic work;
    scheduling_resource image;
    scheduling_resource whole;
    Resource picture;
    float height;

    auto reads(std::vector<Resource> resources) const -> Reads {
        const std::vector reach(resources.size(), Reach{});
        return {.resources = std::move(resources), .records = {Record{work}}, .reach = reach};
    }
};

struct Laid {
    Resource pieces;
    Resource edges;
    scheduling_resource table;
    Resource tesserae{};
    Resource contours{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto colors_of(std::uint32_t width, std::uint32_t height) -> scheduling_resource { return as_role(imaging_mosaic_role_colors, plane(scheduling_format_rgba16_float, width, height)); }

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

auto latticed(Plan& plan, Commission order) -> Laid {
    constexpr auto margins = 2U * imaging_mosaic_margin;
    auto& texels = order.work.texels;
    texels = {.x = fitted(order.whole.extent[0], order.height * order.work.proportion), .y = fitted(order.whole.extent[1], order.height)};
    const auto laid = plan.run({.function = "imaging_mosaic_lattice"}, pieces_of(order.image), order.reads({}));
    return {.pieces = laid[0], .edges = laid[1], .table = colors_of(texels.x + margins, texels.y + margins)};
}

auto ruled(const imaging_mosaic& work, float spacing) -> Stripes {
    const auto& rows = work.rows;
    const auto middle = 1.0F / rows.finest;
    const auto weighed = [&](float weight) { return (1.0F - middle) * weight; };
    return {
        .spacing = spacing,
        .pitch = work.proportion,
        .stagger = rows.stagger,
        .angle = rows.turn,
        .crowding = rows.crowding,
        .middle = middle,
        .reach = rows.finest,
        .tone = {weighed(rows.weights.x), weighed(rows.weights.y), weighed(rows.weights.z), weighed(rows.weights.w)},
        .ground = middle + weighed(rows.ground),
        .course = work.course,
        .level = 0U
    };
}

auto closest(const imaging_mosaic& work) -> float {
    const auto& rows = work.rows;
    const auto aspect = 1.0F / work.proportion;
    return work.arrangement == imaging_mosaic_arrangement_points ? rows.finest * std::max(aspect, 1.0F)
                                                                 : std::max(std::pow(rows.finest, rows.crowding.x), aspect * std::pow(rows.finest, rows.crowding.y));
}

auto cut(Plan& plan, const Commission& order) -> Laid {
    constexpr auto uneven = 1.5F;
    const auto& work = order.work;
    const auto& whole = order.whole;
    const auto rows = ruled(work, order.height);
    const auto grid = Stripe_grid::over(whole.extent[0], whole.extent[1], rows.spacing, closest(work));
    const bool pointed = work.arrangement == imaging_mosaic_arrangement_points;
    const bool stood = plan.holds(imaging_mosaic_role_tesserae);
    const auto table = plane(scheduling_format_rgba32_uint, stood ? work.texels.x : grid.width, stood ? work.texels.y : grid.height);
    const auto count = table.extent[0] * table.extent[1];
    const auto lead =
        stood ? Rows_lead{.contours = plan.supplied(imaging_mosaic_role_contours, any_size(whole))} : led(plan, rows, imaging_mosaic_role_guides, order.picture, whole.extent[0], whole.extent[1]);
    const auto contours = stood || lead.contours == Resource::none ? lead.contours : plan.delivered(imaging_mosaic_role_contours, lead.contours);
    const bool varies = pointed || std::max(work.rows.crowding.x, work.rows.crowding.y) > 0.0F;
    const auto farthest = 0.5F * order.height * std::hypot(work.proportion, 1.0F) * (varies ? std::max(work.rows.finest, uneven) : uneven);
    const auto owned = [&](Resource sites) { return site_owners(plan, whole, table, sites, contours, farthest); };
    const auto stands = [&](std::uint32_t round) { return round == work.rounds ? as_role(imaging_mosaic_role_tesserae, table) : table; };
    const auto settled = [&](Resource sites, Resource sums, std::uint32_t round) {
        return plan.run({.function = "imaging_mosaic_settled"}, stands(round), order.reads({sites, pointed ? lead.directions : Resource::none, sums}));
    };
    const auto points = [&] {
        const auto content = plane(scheduling_format_any, work.texels.x, work.texels.y);
        const auto counted = plan.run({.function = "imaging_mosaic_points"},
            std::array{plane(scheduling_format_r32_uint, work.texels.x, work.texels.y), plane(scheduling_format_rgba32_float, work.texels.x, work.texels.y)},
            {.resources = {plan.supplied(imaging_mosaic_role_points, content)}, .records = {Record{site_layout(whole, table)}}});
        return settled(Resource::none, numbered_sums(plan, counted[1], counted[0], content, count, false), 0U);
    };
    const auto along = [&] {
        const Stripe_pairs kept{.first = 0U, .stripes = imaging_mosaic_role_rows, .waves = imaging_mosaic_role_rows};
        const auto detail = plan.supplied(imaging_mosaic_role_detail, whole);
        return sites_along_rows(plan, whole, stands(0U), rows.stagger, stripes(plan, rows, grid, lead, detail, kept));
    };
    const auto settling = [&] {
        return std::ranges::fold_left(std::views::indices(work.rounds), pointed ? points() : along(), [&](Resource sites, std::uint32_t round) {
            return settled(sites, numbered_sums(plan, Resource::none, owned(sites), table, count, true), round + 1U);
        });
    };
    const auto laid = stood ? plan.supplied(imaging_mosaic_role_tesserae, table) : settling();
    const auto pieces = plan.run({.function = "imaging_mosaic_tesserae"}, pieces_of(order.image), order.reads({laid, owned(laid), contours}));
    return {.pieces = pieces[0], .edges = pieces[1], .table = colors_of(table.extent[0], table.extent[1]), .tesserae = laid, .contours = contours};
}

auto leaded(Plan& plan, const Commission& order) -> Laid {
    const auto [width, height, depth] = order.image.extent;
    const auto& leading = order.work.leading;
    const auto continued = [](std::uint32_t repeats) static { return repeats != 0U ? metal_wrap_mode_code_periodic : metal_wrap_mode_code_clamp; };
    const auto drawing = plan.supplied(imaging_mosaic_role_drawing, order.image);
    const auto mask = plan.run({.function = "imaging_mosaic_borders"}, plane(scheduling_format_r8_unorm, width, height), order.reads({drawing}));
    const auto nearest = Nearest_sites::of(
        plan, {.threshold = 0.5F, .first = 1U, .second = 1U, .complement = 1U, .across = continued(leading.across), .down = continued(leading.down), .texel_size = {1.0F, 1.0F}}, mask, width, height);
    const auto sites = nearest.labels(plan, plane(scheduling_format_rgba16_unorm, width, height));
    const auto field = nearest.field(plan, plane(scheduling_format_rgba32_float, width, height));
    const auto laid = plan.run({.function = "imaging_mosaic_drawing"}, pieces_of(order.image), order.reads({drawing, sites, field}));
    return {.pieces = laid[0], .edges = laid[1], .table = numbered_colors(order.work)};
}

auto laid_out(Plan& plan, const Commission& order) -> Laid {
    const auto supplied = [&] {
        const auto [pieces, edges] = pieces_of(order.image);
        return Laid{.pieces = plan.supplied(imaging_mosaic_role_pieces, pieces), .edges = plan.supplied(imaging_mosaic_role_edges, edges), .table = numbered_colors(order.work)};
    };
    const auto arranged = [&] {
        switch (order.work.arrangement) {
        case imaging_mosaic_arrangement_lattice:
            return latticed(plan, order);
        case imaging_mosaic_arrangement_rows:
        case imaging_mosaic_arrangement_points:
            return cut(plan, order);
        case imaging_mosaic_arrangement_drawing:
            return leaded(plan, order);
        }
        return Laid{};
    };
    return plan.holds(imaging_mosaic_role_pieces) ? supplied() : arranged();
}

// --- [PLAN]

auto carried(const imaging_mosaic& work, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    constexpr double widest = std::numeric_limits<std::uint16_t>::max();
    constexpr double longest = 8.0;
    constexpr double rounds = 32.0;
    constexpr double finest = 16.0;
    constexpr double proportions = 16.0;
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
        within("numbers", work.numbers, measured ? 0.0 : 1.0, double{numbers_across} * double{grid_longest_side}),
        within("texels", std::min(work.texels.x, work.texels.y), pointed || (cuts && stood) ? 1.0 : 0.0, widest),
        within("size", measured ? double{work.size} : pixel, pixel, longest),
        within("proportion", measured ? double{work.proportion} : 1.0, 1.0 / proportions, proportions),
        within("rows.finest", cuts ? double{work.rows.finest} : 1.0, 1.0, finest),
        within_limits(work, work.rounds));
}

auto planned(const imaging_mosaic& work, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    Plan plan{request, imaging_mosaic_role_shown};
    return carried(work, request).transform([&] {
        const auto image = plan.picture(scheduling_format_any);
        const Commission order{
            .work = work,
            .image = image,
            .whole = plane(scheduling_format_any, work.whole.x, work.whole.y),
            .picture = plan.supplied(imaging_mosaic_role_picture, image),
            .height = static_cast<float>(std::min(work.whole.x, work.whole.y)) * work.size
        };
        const auto laid = laid_out(plan, order);
        const auto table = [&](imaging_mosaic_role role) { return plan.supplied(role, any_size(image)); };
        const auto sums = numbered_sums(plan, order.picture, laid.pieces, image, laid.table.extent[0] * laid.table.extent[1], false);
        const auto colors =
            plan.run({.function = "imaging_mosaic_colors"}, laid.table, order.reads({table(imaging_mosaic_role_glasses), table(imaging_mosaic_role_borders), laid.tesserae, laid.contours, sums}));
        const auto wanted = [&](imaging_mosaic_role role, scheduling_format format) { return plan.wants(role) ? as_role(role, plan.picture(format)) : scheduling_resource{}; };
        plan.output({.function = "imaging_mosaic"},
            std::array{wanted(imaging_mosaic_role_shown, scheduling_format_any), wanted(imaging_mosaic_role_surface, scheduling_format_rgba16_float)},
            order.reads({order.picture, laid.pieces, laid.edges, colors, laid.tesserae}));
        return std::move(plan);
    });
}

}

// --- [INTERFACE]

extern "C" auto imaging_mosaic_plan(const imaging_mosaic* mosaic, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(placed(*mosaic, *request), *request); }, storage, size, refusal);
}

}
