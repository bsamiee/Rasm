#include <catch2/catch_test_macros.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <ranges>
#include <vector>

#include "graphics/shading/fields/branches.h"
#include "graphics/simulation/growth/discharge.h"

namespace graphics::simulation {

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr auto cells = 50U;
constexpr auto wall = 28U;
constexpr auto step = 0.02F;

constexpr auto open(std::uint32_t column, std::uint32_t line) -> bool { return line != wall || (column >= 38U && column < 42U); }

auto struck(const std::vector<float>& openness, float least) -> std::vector<field_branch_station> {
    const std::array tips{simulation_growth_tip{.position = {.x = 0.3F, .y = 0.03F, .z = 0}, .heading = {.x = 0, .y = 1, .z = 0}, .time = 0}};
    const std::array targets{packed_float3{.x = 0.25F, .y = 0.95F, .z = 0}};
    const simulation_discharge_scene scene{
        .ground =
            {.domain = {.size = {.x = 1, .y = 1, .z = 0.001F}, .lower = {}, .upper = {}}, .cells = {cells, cells, 1U}, .openness = openness.empty() ? nullptr : openness.data(), .opening = nullptr},
        .tips = tips.data(),
        .tip_count = tips.size(),
        .targets = targets.data(),
        .target_count = targets.size(),
        .parameters = {
            .step = step,
            .speed = 1.0F,
            .duration = std::numeric_limits<float>::infinity(),
            .exponent = 4.0F,
            .pull = 3.0F,
            .least = least,
            .strikes = 1,
            .most = 1U << 13U,
            .seed = {.seed = 5, .draw = 0, .stream = 0},
            .girth = {.tip = 0.001F, .widest = 0.01F, .power = 2, .thickening = 0}
        }
    };
    std::vector<field_branch_station> rows(simulation_discharge_grow(&scene, nullptr, 0, nullptr));
    REQUIRE(simulation_discharge_grow(&scene, rows.data(), rows.size(), nullptr) == rows.size());
    REQUIRE(rows.size() > 20U);
    return rows;
}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("The first way of a discharge runs whole from its start to its target", "[growth]") {
    const auto rows = struck({}, 0.0F);
    const auto way = rows | std::views::take_while([](const field_branch_station& row) static { return row.order == 0U; }) | std::ranges::to<std::vector>();
    CHECK(std::ranges::all_of(std::views::indices(way.size()), [&](std::size_t row) { return way[row].parent == row; }));
    CHECK(way.back().position.x == 0.25F);
    CHECK(way.back().position.y == 0.95F);
}

TEST_CASE("A discharge reaches earth through the one gap of a wall", "[growth]") {
    const auto openness =
        std::views::indices(cells * cells) | std::views::transform([](std::uint32_t cell) static { return open(cell % cells, cell / cells) ? 1.0F : 0.0F; }) | std::ranges::to<std::vector>();
    const auto rows = struck(openness, 0.0F);
    const auto line = [](const field_branch_station& row) static { return row.position.y * float{cells}; };
    const auto last = std::ranges::find_if(rows, [](const field_branch_station& row) static { return row.order > 0U; }) - 1;
    CHECK(last->position.y == 0.95F);
    const auto passing = rows | std::views::filter([&](const field_branch_station& row) { return row.parent > 0U && (line(row) > float{wall}) != (line(rows[row.parent - 1U]) > float{wall}); });
    CHECK_FALSE(passing.empty());
    CHECK(std::ranges::all_of(passing, [](const field_branch_station& row) static { return row.position.x * float{cells} > 37.0F && row.position.x * float{cells} < 43.0F; }));
}

TEST_CASE("Forks shorter than the least one asked for are left out", "[growth]") {
    constexpr auto least = 0.1F;
    const auto rows = struck({}, least);
    const auto opens = [&](std::size_t row) { return rows[row].parent > 0U && rows[row].parent != row; };
    std::ranges::for_each(std::views::indices(rows.size()) | std::views::filter(opens), [&](std::size_t head) {
        std::vector<bool> below(rows.size());
        std::ranges::for_each(std::views::indices(rows.size()), [&](std::size_t row) { below[row] = row == head || (rows[row].parent > 0U && below[rows[row].parent - 1U]); });
        const auto reach = std::ranges::max(
            std::views::indices(rows.size()) | std::views::filter([&](std::size_t row) { return bool{below[row]}; }) | std::views::transform([&](std::size_t row) { return rows[row].distance; }));
        CHECK(reach - rows[rows[head].parent - 1U].distance >= least - (0.01F * step));
    });
}

}
