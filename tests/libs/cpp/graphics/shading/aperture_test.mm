#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <functional>
#include <numbers>
#include <ranges>
#include <vector>

#include "dispatch.hpp"

extern "C" {
#include "graphics/shading/aperture.h"
}

namespace {

using Catch::Matchers::WithinAbs;
using shading::texture_probe;

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Summed iris mass recovers the polygon or circle area under squeeze and central obstruction", "[gpu][shading][iris]") {
    const auto [blades, roundness, obstruction, squeeze, radius] = GENERATE(table<int, float, float, float, float>(
        {{5, 0, 0, 1, 2.5F}, {6, 0, 0.3F, 1.5F, 2.5F}, {7, 1, 0.4F, 2.0F, 2.5F}, {5, 0.5F, 0.2F, 1.3F, 2.5F}, {5, 1, 0, 1, 2.5F}, {5, 1, 1, 1, 2.5F}, {5, 0, 0, 1, 0}}));
    CAPTURE(blades, roundness, obstruction, squeeze, radius);
    const std::array iris{metal_iris_parameters{.blades = blades, .rotation = 0.23F, .roundness = roundness, .obstruction = obstruction, .squeeze = squeeze, .circumradius = 1}};
    constexpr double half = 0.5;
    constexpr int side = 16;
    const auto boxes = std::ranges::to<std::vector<std::array<float, 4>>>(std::views::indices(side * side) | std::views::transform([](auto index) {
        const auto col = (index / side) - (side / 2);
        const auto row = (index % side) - (side / 2);
        return std::array<float, 4>{float(half * col), float(half * row), float(half * (col + 1)), float(half * (row + 1))};
    }));
    const std::array rule{
        std::array<float, 4>{-0.960289856F, 0.101228536F, 0, 0},
        std::array<float, 4>{-0.796666477F, 0.222381034F, 0, 0},
        std::array<float, 4>{-0.525532410F, 0.313706646F, 0, 0},
        std::array<float, 4>{-0.183434642F, 0.362683783F, 0, 0},
        std::array<float, 4>{0.183434642F, 0.362683783F, 0, 0},
        std::array<float, 4>{0.525532410F, 0.313706646F, 0, 0},
        std::array<float, 4>{0.796666477F, 0.222381034F, 0, 0},
        std::array<float, 4>{0.960289856F, 0.101228536F, 0, 0}
    };
    const auto result = texture_probe<float>("iris_probe", boxes.size(), MTLSizeMake(rule.size(), 1, 1), rule, iris, std::array{radius}, boxes);
    const double area = std::ranges::fold_left(result, 0.0, std::plus{});
    const double polygon = 0.5 * blades * std::sin(2 * std::numbers::pi / blades);
    const auto curvature = double(roundness);
    const double half_chord = curvature * std::sin(std::numbers::pi / blades);
    const double segment = curvature > 0 ? (std::asin(half_chord) - (half_chord * std::sqrt(1 - (half_chord * half_chord)))) / (curvature * curvature) : 0;
    const double unsqueezed = polygon + (blades * segment);
    const double expected = unsqueezed * double(radius) * double(radius) * (1.0 - (double(obstruction) * double(obstruction))) / double(squeeze);
    CHECK_THAT(area, WithinAbs(expected, 0.025));
    CHECK(std::ranges::all_of(result, [](float mass) { return mass >= 0 && mass <= 0.25001F; }));
}

}
