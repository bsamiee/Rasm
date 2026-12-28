#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <initializer_list>
#include <limits>
#include <ranges>
#include <utility>
#include <vector>

#include "graphics/simulation/particles/neighbors.h"
#include "metal/operation.hpp"

namespace {

using Catch::Matchers::RangeEquals;
using test::metal::Operation_stage;

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("every point stands in the span of its own cell, in the order of the points, and one without a place in none", "[native][gpu][simulation]") {
    constexpr auto lost_every = 7U;
    const auto [deep, count] = GENERATE(table<std::uint32_t, std::uint32_t>({{1U, 1U}, {1U, 3000U}, {7U, 3000U}}));
    CAPTURE(deep, count);
    const simulation_neighbors neighbors{.grid = {.lower = {}, .reach = 0.1F, .cells = {9U, 5U, deep}, .stride = 3U}, .capacity = count};
    const auto& grid = neighbors.grid;
    const auto cells = 9U * 5U * deep;
    const auto along = [&](std::uint32_t at) { return std::fmod(float(at + 1U) * 0.754877666F, 1.0F) * float(grid.cells[at % 3U]); };
    const auto lost = [&](std::uint32_t point) { return point % lost_every == lost_every - 1U; };
    const auto placed = [&](std::uint32_t at) {
        const auto cell = std::floor(along(at));
        return lost(at / 3U) ? std::numeric_limits<float>::quiet_NaN() : (cell + 0.1F + 0.8F * (along(at) - cell)) * grid.reach;
    };
    const auto points = std::views::indices(3U * count) | std::views::transform(placed) | std::ranges::to<std::vector>();
    const auto cell_of = [&](std::uint32_t point) {
        const auto axis = [&](std::uint32_t at) { return static_cast<std::uint32_t>(along(3U * point + at)); };
        return lost(point) ? cells : axis(0U) + grid.cells[0] * (axis(1U) + grid.cells[1] * axis(2U));
    };
    auto expected = std::views::indices(count) | std::views::transform([&](std::uint32_t point) { return std::array{cell_of(point), point}; }) | std::ranges::to<std::vector>();
    std::ranges::sort(expected);
    @autoreleasepool {
        const Operation_stage stage{1U, 1U, SIMULATION_SHADERS};
        const std::initializer_list<test::metal::Supplied> supplied{{simulation_neighbors_role_points, stage.buffer(points)}};
        const auto order = stage.items<std::array<std::uint32_t, 2>>(simulation_neighbors_plan, neighbors, simulation_neighbors_role_order, count, supplied);
        const auto starts = stage.items<std::uint32_t>(simulation_neighbors_plan, neighbors, simulation_neighbors_role_starts, cells + 1UZ, supplied);
        const auto first = [&](std::uint32_t cell) { return static_cast<std::uint32_t>(std::ranges::count_if(expected, [cell](const auto& pair) { return pair[0] < cell; })); };
        CHECK_THAT(order, RangeEquals(expected));
        CHECK_THAT(starts, RangeEquals(std::views::indices(cells + 1U) | std::views::transform(first) | std::ranges::to<std::vector>()));
    }
}

}
