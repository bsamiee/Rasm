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

#include "graphics/imaging/analysis/stripes.hpp"
#include "graphics/imaging/analysis/structure_tensor.hpp"
#include "graphics/imaging/filters/distance_transform.h"
#include "graphics/imaging/filters/distance_transform.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [TYPES] ---------------------------------------------------------------------------

struct Commission {
    const imaging_mosaic_work& work;
    scheduling_resource image;
    Resource picture;
    Resource form;
};

struct Laid {
    Resource pieces;
    Resource edges;
    scheduling_resource table;
};

struct Tesserae {
    Resource sites;
    Resource form;
    imaging_mosaic_laying record;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto colors_of(std::uint32_t width, std::uint32_t height) -> scheduling_resource { return as_role(imaging_mosaic_role_colors, plane(scheduling_format_rgba16_float, width, height)); }

auto pieces_of(const scheduling_resource& image) -> std::array<scheduling_resource, 2> {
    return {
        as_role(imaging_mosaic_role_pieces, plane(scheduling_format_r32_uint, image.extent[0], image.extent[1])),
        as_role(imaging_mosaic_role_edges, plane(scheduling_format_rgba16_float, image.extent[0], image.extent[1]))
    };
}

// --- [LATTICE]

auto latticed(Plan& plan, const Commission& order) -> Laid {
    const auto& work = order.work;
    const auto& image = order.image;
    const auto fitted = [](std::uint32_t pixels, float pitch) static {
        return static_cast<std::uint32_t>(std::clamp(std::nearbyint(static_cast<float>(pixels) / pitch), 1.0F, static_cast<float>(pixels)));
    };
    const imaging_mosaic_grid lattice{.columns = fitted(image.extent[0], work.piece.x), .rows = fitted(image.extent[1], work.piece.y), .cuts = work.cuts};
    const auto laid = plan.run({.function = "imaging_mosaic_lattice"}, pieces_of(image), {.records = {Record{lattice}}});
    constexpr auto margins = 2U * imaging_mosaic_margin;
    return {.pieces = laid[0], .edges = laid[1], .table = colors_of(lattice.columns + margins, lattice.rows + margins)};
}

// --- [TESSERAE]

auto size_ratio(const imaging_mosaic_work& work) -> float {
    const bool varies = work.arrangement == imaging_mosaic_arrangement_points || std::max(work.rows.crowding.x, work.rows.crowding.y) > 0.0F;
    return varies ? std::max(work.rows.reach, 1.0F) : 1.0F;
}

auto least_spacing(const imaging_mosaic_work& work) -> float { return std::min(work.piece.x, work.piece.y) / size_ratio(work); }

auto longest_reach(const imaging_mosaic_work& work) -> float {
    constexpr auto uneven = 1.5F;
    return 0.5F * std::hypot(work.piece.x, work.piece.y) * std::max(size_ratio(work), uneven);
}

auto directions(Plan& plan, const Commission& order) -> Resource {
    const auto content = plane(scheduling_format_rgba16_float, order.image.extent[0], order.image.extent[1]);
    return order.form != Resource::none ? order.form : form(plan, {Form_guide{.picture = order.picture}}, content, order.work.smoothing);
}

auto on_grid(const Commission& order, const Stripe_grid& grid) -> imaging_mosaic_laying {
    const auto& work = order.work;
    const auto& image = order.image;
    return {
        .extent = {.x = static_cast<float>(image.extent[0]), .y = static_cast<float>(image.extent[1])},
        .half_extent = {.x = 0.5F * work.piece.x, .y = 0.5F * work.piece.y},
        .columns = grid.width,
        .rows = grid.height,
        .stagger = work.rows.stagger,
        .reach = longest_reach(work),
        .fitting = work.fitting
    };
}

auto along_rows(Plan& plan, const Commission& order) -> Tesserae {
    const auto& work = order.work;
    const auto& image = order.image;
    const auto detail = plan.supplied(imaging_mosaic_role_detail, plane(scheduling_format_any, image.extent[0], image.extent[1]));
    auto grid = Stripe_grid::over(image.extent[0], image.extent[1], least_spacing(work));
    grid.spacing *= work.piece.y / least_spacing(work);
    auto rows = work.rows;
    rows.pitch = work.piece.x / work.piece.y;
    const auto solved = stripes(plan, rows, grid, directions(plan, order), detail);
    const auto record = on_grid(order, grid);
    const auto sites =
        plan.run({.function = "imaging_mosaic_rows"}, plane(scheduling_format_rgba32_uint, grid.width, grid.height), {.resources = {solved.stripes, solved.waves}, .records = {Record{record}}});
    return {.sites = sites, .form = Resource::none, .record = record};
}

auto at_points(Plan& plan, const Commission& order) -> Tesserae {
    const auto& work = order.work;
    const auto& image = order.image;
    const auto points = plan.supplied(imaging_mosaic_role_points, plane(scheduling_format_any, work.points[0], work.points[1]));
    const auto along = directions(plan, order);
    const auto record = on_grid(order, Stripe_grid::over(image.extent[0], image.extent[1], least_spacing(work)));
    const auto claims = plan.scratch(scheduling::buffer(std::uint64_t{record.columns} * record.rows * sizeof(std::uint32_t), true));
    plan.add({.function = "imaging_mosaic_claims", .grid = {work.points[0], work.points[1], 1U}, .cut = scheduling_axis_flags_all},
        {{.kind = scheduling_argument_kind_texture, .resource = std::to_underlying(points), .access = scheduling_access_read},
            {.kind = scheduling_argument_kind_buffer, .resource = std::to_underlying(claims), .access = scheduling_access_updated}},
        {.records = {Record{record}}});
    const auto sites =
        plan.run({.function = "imaging_mosaic_points"}, plane(scheduling_format_rgba32_uint, record.columns, record.rows), {.resources = {points, along, claims}, .records = {Record{record}}});
    return {.sites = sites, .form = along, .record = record};
}

auto cut(Plan& plan, const Commission& order, const Tesserae& start) -> Laid {
    const auto& image = order.image;
    const auto columns = start.record.columns;
    const auto rows = start.record.rows;
    const Record record{start.record};
    const auto contours = plan.supplied(imaging_mosaic_role_contours, plane(scheduling_format_any, image.extent[0], image.extent[1]));
    const auto owned = [&](Resource sites) { return plan.run({.function = "imaging_mosaic_owners"}, plane(scheduling_format_r32_uint, columns, rows), {.resources = {sites}, .records = {record}}); };
    const auto settled = std::ranges::fold_left(std::views::indices(order.work.rounds), start.sites, [&](Resource sites, std::uint32_t) {
        return plan.run({.function = "imaging_mosaic_settled"}, plane(scheduling_format_rgba32_uint, columns, rows), {.resources = {sites, owned(sites), start.form, contours}, .records = {record}});
    });
    const auto laid = plan.run({.function = "imaging_mosaic_tesserae"}, pieces_of(image), {.resources = {settled, owned(settled)}, .records = {record}});
    return {.pieces = laid[0], .edges = laid[1], .table = colors_of(columns, rows)};
}

// --- [NUMBERED_PIECES]

auto numbered_colors(const imaging_mosaic_work& work) -> scheduling_resource {
    constexpr auto widest = 4096U;
    const auto width = std::clamp(work.numbers, 1U, widest);
    return colors_of(width, (work.numbers + width - 1U) / width);
}

auto leaded(Plan& plan, const Commission& order) -> Laid {
    const auto& [width, height, depth] = order.image.extent;
    const auto& leading = order.work.leading;
    const Record record{leading};
    const auto drawing = plan.supplied(imaging_mosaic_role_drawing, plane(scheduling_format_any, width, height));
    const auto mask = plan.run({.function = "imaging_mosaic_borders"}, plane(scheduling_format_r8_unorm, width, height), {.resources = {drawing}, .records = {record}});
    const auto nearest = Nearest_sites::of(
        plan, {.threshold = 0.5F, .first = 1U, .second = 1U, .complement = 1U, .across = leading.across, .down = leading.down, .texel_size = {.x = 1.0F, .y = 1.0F}}, mask, width, height);
    const auto sites = nearest.labels(plan, plane(scheduling_format_rgba16_unorm, width, height));
    const auto field = nearest.field(plan, plane(scheduling_format_rgba32_float, width, height));
    const auto laid = plan.run({.function = "imaging_mosaic_drawing"}, pieces_of(order.image), {.resources = {drawing, sites, field}, .records = {record}});
    return {.pieces = laid[0], .edges = laid[1], .table = numbered_colors(order.work)};
}

auto supplied_pieces(Plan& plan, const Commission& order) -> Laid {
    const auto [pieces, edges] = pieces_of(order.image);
    return {.pieces = plan.supplied(imaging_mosaic_role_pieces, pieces), .edges = plan.supplied(imaging_mosaic_role_edges, edges), .table = numbered_colors(order.work)};
}

auto laid_out(Plan& plan, const Commission& order) -> Laid {
    const auto arranged = [&] {
        switch (order.work.arrangement) {
        case imaging_mosaic_arrangement_lattice:
            return latticed(plan, order);
        case imaging_mosaic_arrangement_rows:
            return cut(plan, order, along_rows(plan, order));
        case imaging_mosaic_arrangement_points:
            return cut(plan, order, at_points(plan, order));
        case imaging_mosaic_arrangement_drawing:
            return leaded(plan, order);
        }
        return Laid{};
    };
    return plan.holds(imaging_mosaic_role_pieces) ? supplied_pieces(plan, order) : arranged();
}

auto colored(Plan& plan, const Commission& order, const Laid& laid) -> Resource {
    const auto& image = order.image;
    const auto sums = plan.scratch(scheduling::buffer(std::uint64_t{laid.table.extent[0]} * laid.table.extent[1] * sizeof(imaging_mosaic_sum), true));
    plan.add({.function = "imaging_mosaic_sums", .grid = {(image.extent[0] + imaging_mosaic_strip - 1U) / imaging_mosaic_strip, image.extent[1], 1U}, .cut = scheduling_axis_flags_all},
        {{.kind = scheduling_argument_kind_texture, .resource = std::to_underlying(order.picture), .access = scheduling_access_read},
            {.kind = scheduling_argument_kind_texture, .slot = 1U, .resource = std::to_underlying(laid.pieces), .access = scheduling_access_read},
            {.kind = scheduling_argument_kind_buffer, .resource = std::to_underlying(sums), .access = scheduling_access_updated}});
    return plan.run({.function = "imaging_mosaic_colors"}, laid.table, {.resources = {sums}});
}

// --- [REFUSALS]

auto carried(const imaging_mosaic_work& work, const scheduling_request& request, const Plan& plan) -> std::expected<void, scheduling_refusal> {
    constexpr double widest = std::numeric_limits<std::uint16_t>::max();
    constexpr double longest = 4096.0;
    constexpr double rounds = 32.0;
    constexpr double window = imaging_mosaic_window;
    constexpr double settling = 4.0;
    const bool brought = plan.holds(imaging_mosaic_role_pieces);
    const bool pointed = !brought && work.arrangement == imaging_mosaic_arrangement_points;
    const bool drawn = !brought && work.arrangement == imaging_mosaic_arrangement_drawing;
    const bool measured = !brought && !drawn;
    const bool cuts = measured && work.arrangement != imaging_mosaic_arrangement_lattice;
    const auto searched = [&] { return cuts ? double{longest_reach(work)} / (double{request.width} / Stripe_grid::over(request.width, request.height, least_spacing(work)).width) : 0.0; };
    const auto needs = [&](bool wanted, imaging_mosaic_role role, const char* control) { return within(control, plan.holds(role) ? 1.0 : 0.0, wanted ? 1.0 : 0.0, 1.0); };
    return within("width", request.width, 1.0, widest)
        .and_then([&] { return within("height", request.height, 1.0, widest); })
        .and_then([&] { return needs(true, imaging_mosaic_role_picture, "picture"); })
        .and_then([&] { return needs(brought, imaging_mosaic_role_edges, "edges"); })
        .and_then([&] { return within("numbers", work.numbers, measured ? 0.0 : 1.0, std::numeric_limits<std::int32_t>::max()); })
        .and_then([&] { return needs(drawn, imaging_mosaic_role_drawing, "drawing"); })
        .and_then([&] { return needs(pointed, imaging_mosaic_role_points, "points"); })
        .and_then([&] { return within("points", std::min(work.points[0], work.points[1]), pointed ? 1.0 : 0.0, widest); })
        .and_then([&] { return within("piece.x", measured ? double{work.piece.x} : 1.0, 1.0, longest); })
        .and_then([&] { return within("piece.y", measured ? double{work.piece.y} : 1.0, 1.0, longest); })
        .and_then([&] { return within("rows.reach", searched(), 0.0, window - settling); })
        .and_then([&] { return within("rounds", work.rounds, 0.0, rounds); });
}

// --- [PLAN]

auto planned(const imaging_mosaic_work& work, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    Plan plan{request, imaging_mosaic_role_shown};
    return carried(work, request, plan).transform([&] {
        const auto image = plane(scheduling_format_any, request.width, request.height);
        const Commission order{.work = work, .image = image, .picture = plan.supplied(imaging_mosaic_role_picture, image), .form = plan.supplied(imaging_mosaic_role_form, image)};
        const auto laid = laid_out(plan, order);
        const auto colors = colored(plan, order, laid);
        const Record setting{work.setting};
        plan.run({.function = "imaging_mosaic"}, as_role(imaging_mosaic_role_shown, image), {.resources = {order.picture, laid.pieces, laid.edges, colors}, .records = {setting}});
        plan.run({.function = "imaging_mosaic_surface"},
            as_role(imaging_mosaic_role_surface, plane(scheduling_format_rgba16_float, request.width, request.height)),
            {.resources = {laid.pieces, laid.edges}, .records = {setting}});
        return std::move(plan);
    });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto imaging_mosaic_plan(const imaging_mosaic_work* work, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*work, *request); }, storage, size, refusal);
}
