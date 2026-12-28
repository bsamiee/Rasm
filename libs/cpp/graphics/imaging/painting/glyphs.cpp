#include "glyphs.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <utility>
#include <vector>

#include "graphics/imaging/analysis/stripes.h"
#include "graphics/imaging/analysis/stripes.hpp"
#include "graphics/imaging/analysis/structure_tensor.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/kernel.h"
#include "sites.hpp"

namespace graphics::imaging {

namespace {

using scheduling::any_size;
using scheduling::as_role;
using scheduling::every;
using scheduling::greatest_finite;
using scheduling::includes;
using scheduling::least_normal;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Reach;
using scheduling::Record;
using scheduling::Resource;
using scheduling::sized;
using scheduling::supplies;
using scheduling::within;

// --- [TYPES] ---------------------------------------------------------------------------

struct Celled {
    std::uint32_t columns;
    std::uint32_t rows;
    Resource cells{};
    Resource owners{};
    Resource contours{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto fitted(std::uint32_t pixels, float size) -> std::uint32_t { return static_cast<std::uint32_t>(std::clamp(std::nearbyint(static_cast<float>(pixels) / size), 1.0F, static_cast<float>(pixels))); }

auto placed(imaging_glyph_page page, const scheduling_request& request) -> imaging_glyph_page {
    const bool part = page.whole.x != 0U && page.whole.y != 0U;
    page.origin = part ? page.origin : metal_grid_origin{};
    page.whole = part ? page.whole : metal_grid_origin{.x = request.width, .y = request.height};
    return page;
}

auto averaged(Plan& plan, Resource picture, const scheduling_request& request, std::uint32_t width, std::uint32_t height) -> Resource {
    const auto step = [&](Resource read, std::uint32_t across, std::uint32_t down, std::uint32_t taps) {
        return plan.run({.function = "imaging_area_mean", .weight = static_cast<float>(taps)}, plane(scheduling_format_rgba16_float, across, down), {.resources = {read}});
    };
    return step(step(picture, width, request.height, (request.width / width) + 1U), width, height, (request.height / height) + 1U);
}

auto lined(Plan& plan, const imaging_glyph_page& page, Resource picture, float height) -> Celled {
    const auto whole = plane(scheduling_format_any, page.whole.x, page.whole.y);
    const bool stood = plan.holds(imaging_glyph_role_choices);
    const Stripes rows{
        .spacing = height, .pitch = page.aspect, .stagger = 0.0F, .angle = 0.0F, .crowding = {0.0F, 0.0F}, .middle = 1.0F, .reach = 1.0F, .tone = {}, .ground = 1.0F, .course = page.course, .level = 0U
    };
    const auto grid = Stripe_grid::over(page.whole.x, page.whole.y, height, std::max(1.0F, 1.0F / page.aspect));
    const auto table = as_role(imaging_glyph_role_cells, plane(scheduling_format_rgba32_uint, grid.width, grid.height));
    const auto laid = [&] {
        const auto lead = led(plan, rows, imaging_glyph_role_guides, picture, page.whole.x, page.whole.y);
        const Stripe_pairs kept{.first = 0U, .stripes = imaging_glyph_role_rows, .waves = imaging_glyph_role_rows};
        return std::array{
            sites_along_rows(plan, whole, table, 0.0F, stripes(plan, rows, grid, lead, Resource::none, kept)),
            lead.contours == Resource::none ? lead.contours : plan.delivered(imaging_glyph_role_contours, lead.contours)
        };
    };
    const auto [cells, contours] = stood ? std::array{plan.supplied(imaging_glyph_role_cells, table), plan.supplied(imaging_glyph_role_contours, any_size(whole))} : laid();
    const auto farthest = height * std::hypot(page.aspect, 1.0F);
    return {.columns = grid.width, .rows = grid.height, .cells = cells, .owners = site_owners(plan, whole, table, cells, contours, farthest), .contours = contours};
}

auto carried(const imaging_glyph_page& page, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    constexpr double widest = std::numeric_limits<std::uint16_t>::max();
    constexpr double characters = 16384.0;
    constexpr double longest = 8.0;
    constexpr double proportions = 16.0;
    const bool part = page.whole.x != request.width || page.whole.y != request.height;
    const double pixel = 1.0 / std::max(std::min(page.whole.x, page.whole.y), 1U);
    return every(sized(request, widest),
        within("origin.x", page.origin.x, 0.0, static_cast<double>(page.whole.x) - request.width),
        within("origin.y", page.origin.y, 0.0, static_cast<double>(page.whole.y) - request.height),
        supplies(request, imaging_glyph_role_picture, "picture"),
        supplies(request, imaging_glyph_role_sheet, "sheet"),
        supplies(request, imaging_glyph_role_choices, "choices", part),
        supplies(request, imaging_glyph_role_inks, "inks", part),
        supplies(request, imaging_glyph_role_cells, "cells", part && page.course.following > 0.0F),
        within("size", page.size, pixel, longest),
        within("aspect", page.aspect, 1.0 / proportions, proportions),
        within("side", page.side, 1.0, imaging_glyph_side),
        within("count", page.count, 1.0, characters),
        within("areas", page.areas, 1.0, imaging_glyph_areas),
        within("course.motion.span",
            includes(request.held, std::uint32_t{imaging_glyph_role_guides} + imaging_guide_motion) ? std::abs(double{page.course.motion.span}) : 1.0,
            least_normal,
            greatest_finite));
}

auto planned(const imaging_glyph_page& page, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    Plan plan{request, imaging_glyph_role_shown};
    return carried(page, request).transform([&] {
        const Record record{page};
        const auto image = plan.picture(scheduling_format_any);
        const auto picture = plan.supplied(imaging_glyph_role_picture, image);
        const auto sheet = plan.supplied(imaging_glyph_role_sheet, plane(scheduling_format_any, 0U, 0U));
        const auto shorter = static_cast<float>(std::min(page.whole.x, page.whole.y));
        const auto columns = fitted(page.whole.x, shorter * page.size * page.aspect);
        const auto rows = fitted(page.whole.y, shorter * page.size);
        const auto parts = averaged(plan, picture, request, columns * page.areas, rows * page.areas);
        const auto covered = static_cast<float>(page.side * page.side) / static_cast<float>(page.areas * page.areas);
        const auto shapes = plan.run({.function = "imaging_glyph_shapes", .weight = covered},
            plane(scheduling_format_rgba16_float, page.count, ((page.areas * page.areas) + 3U) / 4U),
            {.resources = {sheet}, .records = {record}});
        const auto compared = static_cast<float>(page.count);
        const auto tones = plan.run({.function = "imaging_glyph_ranks", .weight = compared}, plane(scheduling_format_rg32_float, page.count, 1U), {.resources = {shapes}, .records = {record}});
        const auto celled = page.course.following > 0.0F ? lined(plan, page, picture, shorter * page.size) : Celled{.columns = columns, .rows = rows};
        const std::array outputs{
            as_role(imaging_glyph_role_choices, plane(scheduling_format_rgba32_float, celled.columns, celled.rows)),
            as_role(imaging_glyph_role_inks, plane(scheduling_format_rgba16_float, celled.columns, celled.rows))
        };
        const auto chosen =
            plan.run({.function = "imaging_glyph_choices", .weight = page.shaping > 0.0F ? compared : 1.0F}, outputs, {.resources = {parts, shapes, tones, celled.cells}, .records = {record}});
        std::vector drawn{picture, sheet, chosen[0], chosen[1], celled.cells, celled.owners, celled.contours};
        const std::vector reach(drawn.size(), Reach{});
        plan.output({.function = "imaging_glyph_tiles"}, as_role(imaging_glyph_role_shown, image), {.resources = std::move(drawn), .records = {record}, .reach = reach});
        return std::move(plan);
    });
}

}

extern "C" auto imaging_glyph_plan(const imaging_glyph_page* page, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(placed(*page, *request), *request); }, storage, size, refusal);
}

}
