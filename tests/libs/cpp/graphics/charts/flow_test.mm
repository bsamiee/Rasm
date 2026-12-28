#import <Metal/Metal.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <limits>
#include <ranges>

#include "metal/operation.hpp"

extern "C" {
#include "graphics/charts/flow.h"
}

namespace graphics::charts {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

using test::metal::Operation_stage;

constexpr std::uint32_t side = 64U;

constexpr auto flowing(chart_direction direction) -> chart_flow_drawing {
    return {
        .flow = {.step = {1, 1}, .axes = {1, 1}, .reference = 3, .length = 12, .grain = 1, .contrast = 1, .spacing = 16, .steps = 12, .direction = direction, .seed = 5}, .width = side, .height = side
    };
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Streaks run along the field, and those of a stress whichever way its vectors point", "[gpu]") {
    const auto direction = GENERATE(chart_direction_vector, chart_direction_axis);
    CAPTURE(direction);
    const Operation_stage stage{side, side};
    const auto vectors = stage.plane([direction](std::uint32_t x, std::uint32_t y) { return std::array{direction == chart_direction_axis && ((x + y) % 2U) == 0U ? -3.0F : 3.0F, 0.0F, 0.0F, 0.0F}; });
    const auto pixels = stage.picture(chart_flow_plan, flowing(direction), chart_flow_role_streaks, {{.role = chart_flow_role_vectors, .object = vectors}});
    const auto change = [&](std::size_t step) {
        const auto moved = [&](std::size_t at) { return at % side < side - 1U ? std::abs(pixels[at][2] - pixels[at + step][2]) : 0.0F; };
        return std::ranges::fold_left(std::views::indices(pixels.size() - side) | std::views::transform(moved), 0.0F, std::plus{});
    };
    CHECK(3 * change(1U) < change(side));
}

TEST_CASE("Arrows show the mean of the field around them, and stay on it while the page pans", "[gpu]") {
    constexpr float missing = std::numeric_limits<float>::quiet_NaN();
    const Operation_stage stage{side, side};
    const auto vectors =
        stage.plane([](std::uint32_t x, std::uint32_t) static { return x < side / 2U ? std::array{0.0F, x % 2U == 0U ? -1.0F : -3.0F, 0.0F, 0.0F} : std::array{missing, missing, 0.0F, 0.0F}; });
    const auto pointed = [&](float corner) {
        auto drawing = flowing(chart_direction_vector);
        drawing.flow.corner = {corner, 0};
        return stage.items<chart_arrow>(chart_flow_plan, drawing, chart_flow_role_arrows, 25U, {{.role = chart_flow_role_vectors, .object = vectors}});
    };
    const auto resting = pointed(0);
    CHECK_THAT(resting[0].turn, Catch::Matchers::WithinAbs(0, 1e-4));
    CHECK_THAT(resting[0].length, Catch::Matchers::WithinRel(2.0F, 1e-3F));
    CHECK(std::isnan(resting[3].turn));
    CHECK_THAT(pointed(5)[0].at.x, Catch::Matchers::WithinAbs(resting[0].at.x - 5, 1e-3));
}

}
