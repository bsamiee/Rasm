#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <numbers>
#include <ranges>
#include <span>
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
    constexpr auto shaped = [](int blades, float roundness, float obstruction, float squeeze) static {
        return metal_iris_parameters{.blades = blades, .rotation = 0.23F, .roundness = roundness, .obstruction = obstruction, .squeeze = squeeze, .circumradius = 1};
    };
    constexpr std::array irises{shaped(5, 0, 0, 1), shaped(6, 0, 0.3F, 1.5F), shaped(7, 1, 0.4F, 2), shaped(5, 0.5F, 0.2F, 1.3F), shaped(5, 1, 0, 1), shaped(5, 1, 1, 1), shaped(5, 0, 0, 1)};
    constexpr std::array<float, irises.size()> radii{2.5F, 2.5F, 2.5F, 2.5F, 2.5F, 2.5F, 0};
    constexpr double half = 0.5;
    constexpr int side = 16;
    const auto boxes = std::ranges::to<std::vector<std::array<float, 4>>>(std::views::indices(side * side) | std::views::transform([](auto index) {
        const auto col = (index / side) - (side / 2);
        const auto row = (index % side) - (side / 2);
        return std::array<float, 4>{float(half * col), float(half * row), float(half * (col + 1)), float(half * (row + 1))};
    }));
    constexpr std::array<std::array<float, 4>, 8> rule{
        {{-0.960289856F, 0.101228536F},
            {-0.796666477F, 0.222381034F},
            {-0.525532410F, 0.313706646F},
            {-0.183434642F, 0.362683783F},
            {0.183434642F, 0.362683783F},
            {0.525532410F, 0.313706646F},
            {0.796666477F, 0.222381034F},
            {0.960289856F, 0.101228536F}}
    };
    const auto masses =
        texture_probe<float>("iris_probe", irises.size() * boxes.size(), MTLSizeMake(rule.size(), 1, 1), rule, irises, radii, boxes, std::array{static_cast<std::uint32_t>(boxes.size())});
    std::ranges::for_each(std::views::indices(irises.size()), [&](std::size_t index) {
        const auto iris = irises[index];
        const auto radius = double(radii[index]);
        CAPTURE(iris.blades, iris.roundness, iris.obstruction, iris.squeeze, radius);
        const auto result = std::span{masses}.subspan(index * boxes.size(), boxes.size());
        const double polygon = 0.5 * iris.blades * std::sin(2 * std::numbers::pi / iris.blades);
        const auto curvature = double(iris.roundness);
        const double half_chord = curvature * std::sin(std::numbers::pi / iris.blades);
        const double segment = curvature > 0 ? (std::asin(half_chord) - (half_chord * std::sqrt(1 - (half_chord * half_chord)))) / (curvature * curvature) : 0;
        const double unsqueezed = polygon + (iris.blades * segment);
        const double expected = unsqueezed * radius * radius * (1.0 - (double(iris.obstruction) * double(iris.obstruction))) / double(iris.squeeze);
        CHECK_THAT(std::ranges::fold_left(result, 0.0, std::plus{}), WithinAbs(expected, 0.025));
        CHECK(std::ranges::all_of(result, [](float mass) { return mass >= 0 && mass <= 0.25001F; }));
    });
}

}
