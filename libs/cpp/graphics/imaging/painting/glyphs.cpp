#include "glyphs.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <utility>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/kernel.h"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::every;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Reach;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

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

auto carried(const imaging_glyph_page& page, const scheduling_request& request, const Plan& plan) -> std::expected<void, scheduling_refusal> {
    constexpr double widest = std::numeric_limits<std::uint16_t>::max();
    constexpr double characters = 16384.0;
    constexpr double longest = 8.0;
    constexpr double proportions = 16.0;
    const bool part = page.whole.x != request.width || page.whole.y != request.height;
    const double pixel = 1.0 / std::max(std::min(page.whole.x, page.whole.y), 1U);
    const auto needs = [&](bool wanted, imaging_glyph_role role, const char* control) { return within(control, plan.holds(role) ? 1.0 : 0.0, wanted ? 1.0 : 0.0, 1.0); };
    return every(within("width", request.width, 1.0, widest),
        within("height", request.height, 1.0, widest),
        within("origin.x", page.origin.x, 0.0, static_cast<double>(page.whole.x) - request.width),
        within("origin.y", page.origin.y, 0.0, static_cast<double>(page.whole.y) - request.height),
        needs(true, imaging_glyph_role_picture, "picture"),
        needs(true, imaging_glyph_role_sheet, "sheet"),
        needs(part, imaging_glyph_role_choices, "choices"),
        needs(part, imaging_glyph_role_inks, "inks"),
        within("size", page.size, pixel, longest),
        within("aspect", page.aspect, 1.0 / proportions, proportions),
        within("side", page.side, 1.0, imaging_glyph_side),
        within("count", page.count, 1.0, characters),
        within("areas", page.areas, 1.0, imaging_glyph_areas));
}

auto planned(const imaging_glyph_page& page, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    Plan plan{request, imaging_glyph_role_shown};
    return carried(page, request, plan).transform([&] {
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
        const std::array outputs{
            as_role(imaging_glyph_role_choices, plane(scheduling_format_rgba32_float, columns, rows)), as_role(imaging_glyph_role_inks, plane(scheduling_format_rgba16_float, columns, rows))
        };
        const auto chosen = plan.run({.function = "imaging_glyph_choices", .weight = page.shaping > 0.0F ? compared : 1.0F}, outputs, {.resources = {parts, shapes, tones}, .records = {record}});
        plan.output({.function = "imaging_glyph_tiles"},
            as_role(imaging_glyph_role_shown, image),
            {.resources = {picture, sheet, chosen[0], chosen[1]}, .records = {record}, .reach = {Reach{}, Reach{}, Reach{}, Reach{}}});
        return std::move(plan);
    });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto imaging_glyph_plan(const imaging_glyph_page* page, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(graphics::imaging::placed(*page, *request), *request); }, storage, size, refusal);
}
