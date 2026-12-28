#include "mosaics.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <ranges>
#include <utility>
#include <vector>

#include "graphics/imaging/analysis/pyramids.hpp"
#include "graphics/imaging/analysis/stripes.h"
#include "graphics/imaging/analysis/stripes.hpp"
#include "graphics/imaging/analysis/structure_tensor.h"
#include "graphics/imaging/analysis/structure_tensor.hpp"
#include "graphics/imaging/filters/distance_transform.h"
#include "graphics/imaging/filters/distance_transform.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/kernel.h"
#include "graphics/shading/textures.h"

namespace graphics::imaging {

namespace {

using scheduling::any_size;
using scheduling::as_role;
using scheduling::every;
using scheduling::least_normal;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Reach;
using scheduling::Reads;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [TYPES] ---------------------------------------------------------------------------

struct Commission {
    const imaging_mosaic_work& work;
    scheduling_resource image;
    scheduling_resource whole;
    Resource picture;
    imaging_mosaic_laying laying;
    float finer;

    static auto of(Plan& plan, const imaging_mosaic_work& work) -> Commission;

    auto reads(std::vector<Resource> resources) const -> Reads {
        const std::vector reach(resources.size(), Reach{});
        return {.resources = std::move(resources), .records = {Record{laying}}, .reach = reach};
    }

    auto grid(scheduling_format format) const -> scheduling_resource { return plane(format, laying.columns, laying.rows); }

    auto supplied(Plan& plan, imaging_mosaic_role role) const -> Resource { return plan.supplied(role, plane(scheduling_format_any, whole.extent[0], whole.extent[1])); }
};

struct Laid {
    Resource pieces;
    Resource edges;
    scheduling_resource table;
};

struct Outlined {
    Resource outlines;
    Resource contours;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto shorter(const scheduling_resource& whole) -> float { return static_cast<float>(std::min(whole.extent[0], whole.extent[1])); }

auto placed(imaging_mosaic_work work, const scheduling_request& request) -> imaging_mosaic_work {
    const bool part = work.width != 0U && work.height != 0U;
    work.origin = part ? work.origin : metal_grid_origin{};
    work.width = part ? work.width : request.width;
    work.height = part ? work.height : request.height;
    return work;
}

auto colors_of(std::uint32_t width, std::uint32_t height) -> scheduling_resource { return as_role(imaging_mosaic_role_colors, plane(scheduling_format_rgba16_float, width, height)); }

auto pieces_of(const scheduling_resource& image) -> std::array<scheduling_resource, 2> {
    return {
        as_role(imaging_mosaic_role_pieces, plane(scheduling_format_r32_uint, image.extent[0], image.extent[1])),
        as_role(imaging_mosaic_role_edges, plane(scheduling_format_rgba16_float, image.extent[0], image.extent[1]))
    };
}

// --- [LAYING]

auto closest(const imaging_mosaic_work& work) -> float {
    const auto crowded = [&](float share) {
        auto rows = work.rows;
        rows.crowding.x = share;
        return imaging_stripes_crowded(rows);
    };
    const auto aspect = work.piece.y / work.piece.x;
    const auto reached = std::max(work.rows.reach, 1.0F);
    return work.arrangement == imaging_mosaic_arrangement_points ? reached * std::max(aspect, 1.0F) : std::max(crowded(work.rows.crowding.x), aspect * crowded(work.rows.crowding.y));
}

auto Commission::of(Plan& plan, const imaging_mosaic_work& work) -> Commission {
    const auto width = work.width;
    const auto height = work.height;
    const auto whole = plane(scheduling_format_any, width, height);
    const auto image = plan.picture(scheduling_format_any);
    const auto side = shorter(whole);
    const packed_float2 piece{side * work.piece.x, side * work.piece.y};
    const auto fitted = [](std::uint32_t pixels, float pitch) static {
        return static_cast<std::uint32_t>(std::clamp(std::nearbyint(static_cast<float>(pixels) / pitch), 1.0F, static_cast<float>(pixels)));
    };
    const auto finer = closest(work);
    const auto solved = Stripe_grid::over(width, height, piece.y, finer);
    const auto lattice = work.arrangement == imaging_mosaic_arrangement_lattice;
    const auto stood = plan.holds(imaging_mosaic_role_tesserae);
    return {
        .work = work,
        .image = image,
        .whole = whole,
        .picture = plan.supplied(imaging_mosaic_role_picture, image),
        .laying =
            {.extent = {static_cast<float>(width), static_cast<float>(height)},
                .origin = work.origin,
                .half_extent = {0.5F * piece.x, 0.5F * piece.y},
                .columns = lattice ? fitted(width, piece.x)
                           : stood ? work.texels[0]
                                   : solved.width,
                .rows = lattice ? fitted(height, piece.y)
                        : stood ? work.texels[1]
                                : solved.height,
                .stride = 1U,
                .stagger = work.rows.stagger,
                .contrast = work.contrast,
                .cuts = work.cuts,
                .fitting = work.fitting,
                .leading = work.leading},
        .finer = finer
    };
}

auto summed(Plan& plan, const Commission& order, imaging_mosaic_summed what, const scheduling_resource& read, std::vector<Resource> resources, const scheduling_resource& table) -> Resource {
    const std::array constants{scheduling_constant{.index = mosaic_constant_summed, .value = what, .type = scheduling_constant_type_uint}};
    const auto sums = plan.scratch(scheduling::buffer(std::uint64_t{table.extent[0]} * table.extent[1] * sizeof(imaging_mosaic_sum), true));
    plan.update({.function = "imaging_mosaic_sums",
                    .constants = constants.data(),
                    .constant_count = constants.size(),
                    .grid = {(read.extent[0] + imaging_mosaic_strip - 1U) / imaging_mosaic_strip, read.extent[1], 1U},
                    .cut = scheduling_axis_flags_all},
        sums,
        {.resources = std::move(resources), .records = {Record{order.laying}}});
    return sums;
}

// --- [LATTICE]

auto latticed(Plan& plan, const Commission& order) -> Laid {
    const auto laid = plan.run({.function = "imaging_mosaic_lattice"}, pieces_of(order.image), order.reads({}));
    constexpr auto margins = 2U * imaging_mosaic_margin;
    return {.pieces = laid[0], .edges = laid[1], .table = colors_of(order.laying.columns + margins, order.laying.rows + margins)};
}

// --- [TESSERAE]

auto outlined(Plan& plan, const Commission& order) -> Outlined {
    const auto drawn = order.supplied(plan, imaging_mosaic_role_outlines);
    const auto traced = [&] {
        const auto [width, height, depth] = order.whole.extent;
        const auto content = plane(scheduling_format_rgba16_float, width, height);
        const auto detail = static_cast<std::uint32_t>(std::max(order.work.smoothing * shorter(order.whole), 1.0F));
        const auto smooth = drawn != Resource::none ? Resource::none : reduced(plan, order.picture, content, static_cast<std::uint32_t>(std::bit_width(detail)) - 1U, {});
        const auto outlines = plan.run({.function = "imaging_mosaic_outlines"}, content, order.reads({drawn, smooth}));
        const auto nearest = Nearest_sites::of(
            plan, {.threshold = 0.5F, .first = 1U, .second = 2U, .across = metal_wrap_mode_code_clamp, .down = metal_wrap_mode_code_clamp, .texel_size = {1.0F, 1.0F}}, outlines, width, height);
        const auto contours = plan.run({.function = "imaging_mosaic_contours"},
            as_role(imaging_mosaic_role_contours, plane(scheduling_format_rgba32_float, width, height)),
            {.resources = {outlines, nearest.storage}, .records = {Record{nearest.transform}}});
        return Outlined{.outlines = outlines, .contours = contours};
    };
    return plan.holds(imaging_mosaic_role_tesserae)                ? Outlined{.outlines = Resource::none, .contours = plan.supplied(imaging_mosaic_role_contours, any_size(order.whole))}
           : drawn != Resource::none || order.work.contrast > 0.0F ? traced()
                                                                   : Outlined{};
}

auto directions(Plan& plan, const Commission& order, Resource outlines) -> Resource {
    const auto content = plane(scheduling_format_rgba16_float, order.whole.extent[0], order.whole.extent[1]);
    const imaging_structure structure{.deviation = order.work.smoothing * shorter(order.whole), .faint = 0.01F};
    const auto stated = order.supplied(plan, imaging_mosaic_role_form);
    return stated != Resource::none ? stated : form(plan, {{.picture = order.picture}}, content, structure, outlines);
}

auto along_rows(Plan& plan, const Commission& order, Resource outlines, const scheduling_resource& tesserae) -> Resource {
    const auto& work = order.work;
    auto rows = work.rows;
    rows.pitch = work.piece.x / work.piece.y;
    const auto grid = Stripe_grid::over(order.whole.extent[0], order.whole.extent[1], 2.0F * order.laying.half_extent.y, order.finer);
    const auto solved = stripes(plan, rows, grid, directions(plan, order, outlines), order.supplied(plan, imaging_mosaic_role_detail), {.outlines = outlines});
    return plan.run({.function = "imaging_mosaic_rows"}, tesserae, order.reads({solved.stripes, solved.waves}));
}

auto cut(Plan& plan, const Commission& order) -> Laid {
    const auto& work = order.work;
    const auto pointed = work.arrangement == imaging_mosaic_arrangement_points;
    const auto [outlines, contours] = outlined(plan, order);
    const auto tesserae = order.grid(scheduling_format_rgba32_uint);
    const auto stood = [&](std::uint32_t round) { return round == work.rounds ? as_role(imaging_mosaic_role_tesserae, tesserae) : tesserae; };
    const auto along = pointed ? directions(plan, order, outlines) : Resource::none;
    const auto settled = [&](Resource sites, Resource sums, std::uint32_t round) { return plan.run({.function = "imaging_mosaic_settled"}, stood(round), order.reads({sites, along, sums})); };
    const auto owned = [&](Resource sites) {
        constexpr auto uneven = 1.5F;
        const auto varies = pointed || std::max(work.rows.crowding.x, work.rows.crowding.y) > 0.0F;
        const auto largest = std::hypot(order.laying.half_extent.x, order.laying.half_extent.y) * (varies ? std::max(work.rows.reach, uneven) : uneven);
        const auto texels = static_cast<std::uint32_t>(std::ceil(largest * static_cast<float>(order.laying.columns) / order.laying.extent.x));
        const auto searched = [&](Resource owners, std::uint32_t stride) {
            auto round = order;
            round.laying.stride = stride;
            return plan.run({.function = "imaging_mosaic_owners"}, order.grid(scheduling_format_r32_uint), round.reads({sites, owners, contours}));
        };
        const auto flooded = std::ranges::fold_left(std::views::indices(static_cast<std::uint32_t>(std::bit_width(texels))) | std::views::reverse,
            Resource::none,
            [&](Resource owners, std::uint32_t halving) { return searched(owners, 1U << halving); });
        return searched(flooded, 1U);
    };
    const auto points = [&] {
        const auto content = plane(scheduling_format_any, work.texels[0], work.texels[1]);
        return settled(Resource::none, summed(plan, order, imaging_mosaic_summed_points, content, {plan.supplied(imaging_mosaic_role_points, content), Resource::none}, tesserae), 0U);
    };
    const auto settling = [&] {
        return std::ranges::fold_left(std::views::indices(work.rounds), pointed ? points() : along_rows(plan, order, outlines, stood(0U)), [&](Resource sites, std::uint32_t round) {
            return settled(sites, summed(plan, order, imaging_mosaic_summed_places, tesserae, {Resource::none, owned(sites)}, tesserae), round + 1U);
        });
    };
    const auto laid = plan.holds(imaging_mosaic_role_tesserae) ? plan.supplied(imaging_mosaic_role_tesserae, tesserae) : settling();
    const auto pieces = plan.run({.function = "imaging_mosaic_tesserae"}, pieces_of(order.image), order.reads({laid, owned(laid), contours}));
    return {.pieces = pieces[0], .edges = pieces[1], .table = colors_of(order.laying.columns, order.laying.rows)};
}

// --- [NUMBERED_PIECES]

auto numbered_colors(const imaging_mosaic_work& work) -> scheduling_resource {
    constexpr auto widest = 4096U;
    const auto width = std::clamp(work.numbers, 1U, widest);
    return colors_of(width, (work.numbers + width - 1U) / width);
}

auto leaded(Plan& plan, const Commission& order) -> Laid {
    const auto [width, height, depth] = order.image.extent;
    const auto& leading = order.work.leading;
    const auto drawing = plan.supplied(imaging_mosaic_role_drawing, order.image);
    const auto mask = plan.run({.function = "imaging_mosaic_borders"}, plane(scheduling_format_r8_unorm, width, height), order.reads({drawing}));
    const auto nearest =
        Nearest_sites::of(plan, {.threshold = 0.5F, .first = 1U, .second = 1U, .complement = 1U, .across = leading.across, .down = leading.down, .texel_size = {1.0F, 1.0F}}, mask, width, height);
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

// --- [REFUSALS]

auto carried(const imaging_mosaic_work& work, const scheduling_request& request, const Plan& plan) -> std::expected<void, scheduling_refusal> {
    constexpr double widest = std::numeric_limits<std::uint16_t>::max();
    constexpr double longest = 8.0;
    constexpr double rounds = 32.0;
    constexpr double reach = 16.0;
    const bool brought = plan.holds(imaging_mosaic_role_pieces);
    const bool stood = plan.holds(imaging_mosaic_role_tesserae);
    const bool part = work.width != request.width || work.height != request.height;
    const bool measured = !brought && work.arrangement != imaging_mosaic_arrangement_drawing;
    const bool cuts = measured && work.arrangement != imaging_mosaic_arrangement_lattice;
    const bool pointed = cuts && work.arrangement == imaging_mosaic_arrangement_points && !stood;
    const double pixel = 1.0 / std::max(std::min(work.width, work.height), 1U);
    const auto needs = [&](bool wanted, imaging_mosaic_role role, const char* control) { return within(control, plan.holds(role) ? 1.0 : 0.0, wanted ? 1.0 : 0.0, 1.0); };
    return every(within("width", request.width, 1.0, widest),
        within("height", request.height, 1.0, widest),
        within("origin.x", work.origin.x, 0.0, static_cast<double>(work.width) - request.width),
        within("origin.y", work.origin.y, 0.0, static_cast<double>(work.height) - request.height),
        needs(true, imaging_mosaic_role_picture, "picture"),
        needs(brought, imaging_mosaic_role_edges, "edges"),
        needs(part, imaging_mosaic_role_colors, "colors"),
        needs(part && cuts, imaging_mosaic_role_tesserae, "tesserae"),
        needs(!brought && !measured, imaging_mosaic_role_drawing, "drawing"),
        needs(pointed, imaging_mosaic_role_points, "points"),
        within("numbers", work.numbers, measured ? 0.0 : 1.0, std::numeric_limits<std::int32_t>::max()),
        within("texels", std::min(work.texels[0], work.texels[1]), pointed || (cuts && stood) ? 1.0 : 0.0, widest),
        within("piece.x", measured ? double{work.piece.x} : pixel, pixel, longest),
        within("piece.y", measured ? double{work.piece.y} : pixel, pixel, longest),
        within("rows.reach", cuts ? double{work.rows.reach} : 1.0, 1.0, reach),
        within("rows.middle", cuts ? double{work.rows.middle} : 1.0, std::numeric_limits<float>::min(), 1.0),
        within("rounds", work.rounds, 0.0, rounds));
}

// --- [PLAN]

auto planned(const imaging_mosaic_work& work, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    Plan plan{request, imaging_mosaic_role_shown};
    return carried(work, request, plan).transform([&] {
        const auto order = Commission::of(plan, work);
        const auto laid = laid_out(plan, order);
        const auto glasses = plan.supplied(imaging_mosaic_role_glasses, any_size(order.image));
        const auto sums = summed(plan, order, imaging_mosaic_summed_light, order.image, {order.picture, laid.pieces}, laid.table);
        const auto set = [&](std::vector<Resource> resources) {
            auto reads = order.reads(std::move(resources));
            reads.records = {Record{work.setting}, Record{order.laying}};
            return reads;
        };
        const auto colors = plan.run({.function = "imaging_mosaic_colors"}, laid.table, {.resources = {glasses, sums}, .records = {Record{work.setting}}, .reach = {Reach{}, Reach{}}});
        plan.output({.function = "imaging_mosaic"}, as_role(imaging_mosaic_role_shown, order.image), set({order.picture, laid.pieces, laid.edges, colors}));
        plan.output({.function = "imaging_mosaic_surface"}, as_role(imaging_mosaic_role_surface, plan.picture(scheduling_format_rgba16_float)), set({laid.pieces, laid.edges, colors}));
        return std::move(plan);
    });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto imaging_mosaic_plan(const imaging_mosaic_work* work, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(graphics::imaging::placed(*work, *request), *request); }, storage, size, refusal);
}
