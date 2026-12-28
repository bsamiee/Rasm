#include "ornament.h"

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <new>
#include <numbers>
#include <numeric>
#include <ranges>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/ornament.h"

#pragma clang assume_nonnull begin

namespace graphics::imaging {

namespace {

using data::outcomes::borrowed;
using scheduling::as_role;
using scheduling::chain_of;
using scheduling::each_row;
using scheduling::every;
using scheduling::greatest_finite;
using scheduling::least_normal;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Reach;
using scheduling::Record;
using scheduling::sized;
using scheduling::supplies;
using scheduling::within;

// --- [TYPES] ---------------------------------------------------------------------------

struct Cell {
    std::vector<shading_ornament_corner> corners;
    packed_float2 middle;
    std::uint32_t kind;
};

struct Cells {
    std::vector<Cell> listed;
    packed_float2 along;
    packed_float2 up;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CELLS]

auto even(std::uint32_t sides, packed_float2 middle, double first, std::uint32_t kind = 0U) -> Cell {
    const double radius = 0.5 / std::sin(std::numbers::pi / sides);
    const auto corner = [&](std::uint32_t index) {
        const double angle = std::numbers::pi * (first + (2.0 * index / sides));
        return shading_ornament_corner{.place = {middle.x + static_cast<float>(radius * std::cos(angle)), middle.y + static_cast<float>(radius * std::sin(angle))}};
    };
    return {.corners = std::views::indices(sides) | std::views::transform(corner) | std::ranges::to<std::vector>(), .middle = middle, .kind = kind};
}

auto coursed(const imaging_courses& courses) -> Cells {
    constexpr std::uint32_t most_pieces = 64U;
    const std::uint32_t pair = courses.alternating != 0U ? 2U : 1U;
    const std::uint32_t shifted = std::min(courses.offset_every, 16U);
    const std::uint32_t squashed = std::min(courses.squash_every, 16U);
    const std::uint32_t rows = std::lcm(std::lcm(std::max(shifted, 1U), std::max(squashed, 1U)), pair);
    const auto meets = [&](std::uint32_t count) {
        const float times = static_cast<float>(count) / courses.squash;
        return std::round(times) >= 1.0F && std::abs(times - std::round(times)) <= 0.005F * times;
    };
    const auto counts = std::views::iota(1U, most_pieces);
    const auto met = std::ranges::find_if(counts, meets);
    const std::uint32_t across = squashed <= 1U ? 1U : met == counts.end() ? most_pieces : *met;
    const float length = static_cast<float>(pair * across) * courses.width * (squashed == 1U ? courses.squash : 1.0F);
    const auto laid = [=, &courses](std::uint32_t row) {
        const bool tighter = squashed > 1U && row % squashed == 0U;
        const std::uint32_t count = pair * (tighter ? static_cast<std::uint32_t>(std::max(std::round(static_cast<float>(across) / courses.squash), 1.0F)) : across);
        const float span = length / static_cast<float>(count);
        const float start = shifted > 0U && row % shifted == 0U ? -courses.offset * span : 0.0F;
        const auto low = static_cast<float>(row);
        return std::views::indices(count) | std::views::transform([=](std::uint32_t place) {
            const float from = start + (static_cast<float>(place) * span);
            const float to = from + span;
            return Cell{
                .corners = {{.place = {from, low}}, {.place = {to, low}}, {.place = {to, low + 1.0F}}, {.place = {from, low + 1.0F}}},
                .middle = {0.5F * (from + to), low + 0.5F},
                .kind = pair == 2U ? (place + row) % 2U : 0U
            };
        });
    };
    return {.listed = std::views::indices(rows) | std::views::transform(laid) | std::views::join | std::ranges::to<std::vector>(), .along = {length, 0.0F}, .up = {0.0F, static_cast<float>(rows)}};
}

auto cells_of(const imaging_courses& courses) -> Cells {
    constexpr float rise = 0.5F * std::numbers::sqrt3_v<float>;
    switch (courses.cell) {
    case imaging_courses_cell_rectangle:
        return coursed(courses);
    case imaging_courses_cell_hexagon:
        return {.listed = {even(6U, {0.0F, 0.0F}, 0.0)}, .along = {1.5F, rise}, .up = {0.0F, 2.0F * rise}};
    case imaging_courses_cell_triangle:
        return {.listed = {even(3U, {0.5F, rise / 3.0F}, 7.0 / 6.0), even(3U, {1.0F, 2.0F * rise / 3.0F}, 1.0 / 6.0, 1U)}, .along = {1.0F, 0.0F}, .up = {0.5F, rise}};
    }
}

auto dotted(const Cell& cell) -> shading_ornament_arc {
    constexpr float speck = 0x1p-11F;
    return {.from = {cell.middle.x - speck, cell.middle.y}, .to = {cell.middle.x + speck, cell.middle.y}, .bulge = 0.0F, .widths = {0.0F, 0.0F}};
}

// --- [PLAN]

auto refused(const field_made& made, scheduling::Control_name drawn) -> std::expected<void, scheduling_refusal> {
    const auto at = [&](scheduling::Control_name control, bool listed) { return within(control, made.reason, 0U, 0U, listed ? made.entry + 1U : 0U); };
    switch (shading_ornament_reason{made.reason}) {
    case shading_ornament_reason_corners:
    case shading_ornament_reason_open:
    case shading_ornament_reason_contact:
        return at("design.tiles", true);
    case shading_ornament_reason_join:
        return at("design.joins", true);
    case shading_ornament_reason_choice:
        return at("design.choices", true);
    case shading_ornament_reason_steps:
        return at("design.up", false);
    case shading_ornament_reason_memory:
        return std::unexpected{scheduling_refusal{}};
    case shading_ornament_reason_none:
    case shading_ornament_reason_empty:
    case shading_ornament_reason_size:
    case shading_ornament_reason_space:
        return at(drawn, false);
    }
}

auto rows_of(const imaging_ornament& ornament) -> std::expected<std::vector<std::byte>, scheduling_refusal> {
    const auto& strap = ornament.picture.strap;
    const auto made = [&](std::byte* _Nullable block) {
        const auto laid = [&] { return borrowed(ornament.courses).transform([&](const imaging_courses& courses) { return imaging_courses_build(&courses, &strap, block); }); };
        return borrowed(ornament.design)
            .transform([&](const shading_ornament_design& design) { return shading_ornament_build(&design, &strap, block); })
            .or_else(laid)
            .value_or(field_made{.bytes = 0UZ, .reason = shading_ornament_reason_empty, .entry = 0U, .part = 0U, .reserved = 0U});
    };
    const auto asked = made(nullptr);
    return refused(asked, ornament.design != nullptr ? scheduling::Control_name{"design"} : scheduling::Control_name{"courses"}).transform([&] {
        std::vector<std::byte> rows(asked.bytes);
        made(rows.data());
        return rows;
    });
}

auto carried(const imaging_ornament& ornament, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    constexpr double pictures = std::numeric_limits<std::uint64_t>::digits - imaging_ornament_role_followed;
    const auto& picture = ornament.picture;
    const auto laid = [](const imaging_courses& courses, std::uint32_t) static {
        return every(within("courses.cell", static_cast<std::uint32_t>(courses.cell), 0U, static_cast<std::uint32_t>(imaging_courses_cell_triangle)),
            within("courses.width", courses.width, least_normal, greatest_finite),
            within("courses.offset", courses.offset, -greatest_finite, greatest_finite),
            within("courses.squash", courses.squash, least_normal, greatest_finite));
    };
    return every(sized(request),
        supplies(request, imaging_ornament_role_colors, "colors"),
        within("picture.kinds", picture.kinds, 0.0, 1.0),
        within("picture.spread", picture.spread, 0.0, 1.0),
        within("picture.edge", picture.edge, 0.0, greatest_finite),
        within("picture.strap.width", picture.strap.width, 0.0, greatest_finite),
        within("fields", chain_of(ornament.fields).pictures, 0.0, pictures))
        .and_then([&] { return each_row(borrowed(ornament.courses, ornament.design != nullptr ? 0UZ : 1UZ), laid); });
}

auto planned(const imaging_ornament& ornament, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return carried(ornament, request).and_then([&] { return rows_of(ornament); }).transform([&](const std::vector<std::byte>& rows) {
        Plan plan{request, imaging_ornament_role_shown};
        const auto chain = chain_of(ornament.fields);
        auto handles = chain.handles(plan, imaging_ornament_role_followed, 3U);
        const auto colors = plan.supplied(imaging_ornament_role_colors, plane(scheduling_format_any, 0U, 0U));
        plan.output({.function = "imaging_ornament_shown"},
            as_role(imaging_ornament_role_shown, plan.picture(scheduling_format_any)),
            {.resources = {colors},
                .records = {Record{ornament.picture}, Record{rows}, Record{ornament.canvas}, Record{chain.bytes}},
                .constants = {chain.form},
                .handles = std::move(handles),
                .reach = {Reach{}}});
        return plan;
    });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto imaging_courses_build(const imaging_courses* courses, const shading_ornament_strap* strap, void* _Nullable block) noexcept -> field_made try {
    const auto [cells, along, up] = graphics::imaging::cells_of(*courses);
    const bool dots = courses->dotted != 0U;
    const auto corners = cells | std::views::transform(&graphics::imaging::Cell::corners) | std::views::join | std::ranges::to<std::vector>();
    const auto tiles = cells | std::views::transform([](const graphics::imaging::Cell& cell) static {
        return shading_ornament_tile{.corners = static_cast<std::uint32_t>(cell.corners.size()), .kind = cell.kind, .skip = 0U};
    }) | std::ranges::to<std::vector>();
    const auto arcs = cells | std::views::transform(graphics::imaging::dotted) | std::ranges::to<std::vector>();
    const shading_ornament_design design{
        .corners = {corners.data(), static_cast<std::uint32_t>(corners.size()), 0U},
        .tiles = {tiles.data(), static_cast<std::uint32_t>(tiles.size()), 0U},
        .joins = {},
        .arcs = {arcs.data(), dots ? static_cast<std::uint32_t>(arcs.size()) : 0U, 0U},
        .choices = {},
        .symmetry = {.turns = 1U},
        .along = along,
        .up = up,
        .form = dots ? shading_ornament_form_drawn : shading_ornament_form_sides
    };
    return shading_ornament_build(&design, strap, block);
} catch (const std::bad_alloc&) {
    return {.bytes = 0U, .reason = shading_ornament_reason_memory, .entry = 0U, .part = 0U, .reserved = 0U};
}

extern "C" auto imaging_ornament_plan(const imaging_ornament* ornament, const scheduling_request* request, void* _Nullable storage, std::size_t size, scheduling_refusal* _Nullable refusal) noexcept
    -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*ornament, *request); }, storage, size, refusal);
}

#pragma clang assume_nonnull end
