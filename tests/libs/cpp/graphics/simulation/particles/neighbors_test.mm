#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <limits>
#include <ranges>
#include <span>
#include <vector>

#include "graphics/simulation/particles/neighbors.h"
#include "metal/bindings.hxx"
#include "metal/buffer.hxx"
#include "metal/operation.hxx"

namespace {

using Catch::Matchers::RangeEquals;
using test::metal::buffer_span;
using test::metal::supplied;

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("every point stands in the span of its own cell, in the order of the points, and one without a place in none", "[native][gpu][simulation]") {
    constexpr auto lost_every = 7U;
    const auto [deep, count] = GENERATE(table<std::uint32_t, std::uint32_t>({{1U, 1U}, {1U, 3000U}, {7U, 3000U}}));
    CAPTURE(deep, count);
    const simulation_neighbor_grid grid{.reach = 0.1F, .cells = {9U, 5U, deep}, .stride = 3U};
    const auto cells = grid.cells[0] * grid.cells[1] * grid.cells[2];
    const auto along = [&](std::uint32_t at) { return std::fmod(static_cast<float>(at + 1U) * 0.754877666F, 1.0F) * static_cast<float>(std::span{grid.cells}[at % grid.stride]); };
    const auto lost = [](std::uint32_t point) static { return point % lost_every == lost_every - 1U; };
    const auto placed = [&](std::uint32_t at) {
        const auto value = along(at);
        const auto cell = std::floor(value);
        return lost(at / grid.stride) ? std::numeric_limits<float>::quiet_NaN() : (cell + 0.1F + 0.8F * (value - cell)) * grid.reach;
    };
    const auto points = std::views::indices(grid.stride * count) | std::views::transform(placed) | std::ranges::to<std::vector>();
    const auto cell_of = [&](std::uint32_t point) {
        const auto axis = [&](std::uint32_t at) { return static_cast<std::uint32_t>(along(grid.stride * point + at)); };
        return lost(point) ? cells : axis(0U) + grid.cells[0] * (axis(1U) + grid.cells[1] * axis(2U));
    };
    auto expected = std::views::indices(count) | std::views::transform([&](std::uint32_t point) { return std::array{cell_of(point), point}; }) | std::ranges::to<std::vector>();
    std::ranges::sort(expected);
    @autoreleasepool {
        const test::metal::Operation_stage stage{1U, 1U, SIMULATION_SHADERS};
        NS_VALID_UNTIL_END_OF_SCOPE const id<MTLBuffer> order = stage.buffer<std::array<std::uint32_t, 2>>(count);
        NS_VALID_UNTIL_END_OF_SCOPE const id<MTLBuffer> starts = stage.buffer<std::uint32_t>(cells + 1UZ);
        const auto inputs = supplied(simulation_neighbors_role_points, std::array{stage.buffer(points)});
        stage.run(simulation_neighbors_plan, simulation_neighbors{.grid = grid, .capacity = count}, supplied(simulation_neighbors_role_starts, std::array{starts, order}), inputs);
        const auto first = [&](std::uint32_t cell) { return static_cast<std::uint32_t>(std::ranges::distance(expected.begin(), std::ranges::lower_bound(expected, std::array{cell, 0U}))); };
        CHECK_THAT((buffer_span<const std::array<std::uint32_t, 2>>(order).first(count)), RangeEquals(expected));
        CHECK_THAT(buffer_span<const std::uint32_t>(starts).first(cells + 1UZ), RangeEquals(std::views::indices(cells + 1U) | std::views::transform(first)));
    }
}

}
