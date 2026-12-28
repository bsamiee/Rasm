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

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [TYPES] ---------------------------------------------------------------------------

struct Cells {
    std::uint32_t columns;
    std::uint32_t rows;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto cells_of(const imaging_glyph_page& page, const scheduling_request& request) -> Cells {
    const auto fitted = [](std::uint32_t pixels, float size) static {
        return static_cast<std::uint32_t>(std::clamp(std::nearbyint(static_cast<float>(pixels) / size), 1.0F, static_cast<float>(pixels)));
    };
    return {.columns = fitted(request.width, page.cell.x), .rows = fitted(request.height, page.cell.y)};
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
    const auto held = [&](imaging_glyph_role role, const char* control) { return within(control, plan.holds(role) ? 1.0 : 0.0, 1.0, 1.0); };
    return within("width", request.width, 1.0, widest)
        .and_then([&] { return within("height", request.height, 1.0, widest); })
        .and_then([&] { return held(imaging_glyph_role_picture, "picture"); })
        .and_then([&] { return held(imaging_glyph_role_sheet, "sheet"); })
        .and_then([&] { return within("cell.x", page.cell.x, 1.0, widest); })
        .and_then([&] { return within("cell.y", page.cell.y, 1.0, widest); })
        .and_then([&] { return within("side", page.side, 1.0, imaging_glyph_side); })
        .and_then([&] { return within("count", page.count, 1.0, characters); })
        .and_then([&] { return within("areas", page.areas, 1.0, imaging_glyph_areas); });
}

auto planned(const imaging_glyph_page& page, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    Plan plan{request, imaging_glyph_role_shown};
    return carried(page, request, plan).transform([&] {
        const Record record{page};
        const auto image = plane(scheduling_format_any, request.width, request.height);
        const auto picture = plan.supplied(imaging_glyph_role_picture, image);
        const auto sheet = plan.supplied(imaging_glyph_role_sheet, plane(scheduling_format_any, 0U, 0U));
        const auto [columns, rows] = cells_of(page, request);
        const auto parts = averaged(plan, picture, request, columns * page.areas, rows * page.areas);
        const auto covered = static_cast<float>(page.side * page.side) / static_cast<float>(page.areas * page.areas);
        const auto shapes = plan.run({.function = "imaging_glyph_shapes", .weight = covered},
            plane(scheduling_format_rgba16_float, page.count, ((page.areas * page.areas) + 3U) / 4U),
            {.resources = {sheet}, .records = {record}});
        const auto compared = static_cast<float>(page.count);
        const auto tones = plan.run({.function = "imaging_glyph_ranks", .grid = {page.count, 1U, 1U}, .cut = scheduling_axis_flags_x, .weight = compared},
            plane(scheduling_format_rgba32_float, page.count, 2U),
            {.resources = {shapes}, .records = {record}});
        const std::array outputs{
            as_role(imaging_glyph_role_choices, plane(scheduling_format_rgba32_float, columns, rows)), as_role(imaging_glyph_role_inks, plane(scheduling_format_rgba16_float, columns, rows))
        };
        const auto chosen = plan.run({.function = "imaging_glyph_choices", .weight = compared}, outputs, {.resources = {parts, shapes, tones}, .records = {record}});
        plan.output({.function = "imaging_glyph_tiles"}, as_role(imaging_glyph_role_shown, image), {.resources = {picture, sheet, chosen[0], chosen[1]}, .records = {record}});
        return std::move(plan);
    });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto imaging_glyph_plan(const imaging_glyph_page* page, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*page, *request); }, storage, size, refusal);
}
