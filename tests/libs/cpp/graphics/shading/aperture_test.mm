#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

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
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/camera/aperture.h"
}

namespace {

using Catch::Matchers::WithinAbs;

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(shading::Probes, "Iris mass sums to the area of the opening, and drawn points fall in each box by its mass", "[gpu][shading][iris]") {
    constexpr auto shaped = [](int blades, float roundness, float obstruction, float squeeze) static {
        return metal_iris_parameters{.blades = blades, .rotation = 0.23F, .roundness = roundness, .obstruction = obstruction, .squeeze = squeeze, .circumradius = 1};
    };
    constexpr std::array irises{shaped(5, 0, 0, 1), shaped(6, 0, 0.3F, 1.5F), shaped(7, 1, 0.4F, 2), shaped(5, 0.5F, 0.2F, 1.3F), shaped(5, 1, 0, 1), shaped(5, 1, 1, 1), shaped(5, 0, 0, 1)};
    constexpr std::array<float, irises.size()> radii{2.5F, 2.5F, 2.5F, 2.5F, 2.5F, 2.5F, 0};
    constexpr auto boxes = [] static {
        constexpr auto side = 16UZ;
        constexpr float half = static_cast<float>(side) * 0.5F;
        std::array<std::array<float, 4>, side * side> cells{};
        std::ranges::transform(std::views::indices(cells.size()), cells.begin(), [](std::size_t index) static {
            const auto column = index / side;
            const auto row = index % side;
            const float left = 0.5F * (static_cast<float>(column) - half);
            const float top = 0.5F * (static_cast<float>(row) - half);
            return std::array{left, top, left + 0.5F, top + 0.5F};
        });
        return cells;
    }();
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
    constexpr std::uint32_t side = 256;
    constexpr auto draws = std::size_t{side} * side;
    const auto points = probe<std::array<float, 2>>("iris_point_probe", irises.size() * draws, irises, std::array{side});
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
        const auto obstruction = double(iris.obstruction);
        const double expected = unsqueezed * radius * radius * (1.0 - obstruction * obstruction) / double(iris.squeeze);
        CHECK_THAT(std::ranges::fold_left(result, 0.0, std::plus{}), WithinAbs(expected, 0.025));
        std::vector<double> drawn(boxes.size());
        std::ranges::for_each(std::span{points}.subspan(index * draws, draws), [&](const std::array<float, 2>& point) {
            const auto cell = [radius](float at) { return static_cast<std::size_t>(std::clamp(std::floor(double(at) * radius * 2) + 8, 0.0, 15.0)); };
            drawn[(cell(point[0]) * 16U) + cell(point[1])] += expected / static_cast<double>(draws);
        });
        const double box_perimeter = 2;
        const double stratum = std::sqrt(expected) / side;
        CHECK_THAT(result, Catch::Matchers::RangeEquals(drawn, test::Tolerance{.absolute = box_perimeter * stratum + 1e-6}));
    });
}

}
