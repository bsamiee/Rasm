#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <numbers>
#include <ranges>
#include <vector>

#include "metal/image.hpp"

extern "C" {
#include "graphics/imaging/camera/aperture.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Points drawn over an opening fall in each box inside it by the area of the box, and in none beside it", "[gpu][iris]") {
    constexpr auto shaped = [](int blades, float roundness, float obstruction, float squeeze) static {
        return metal_iris_parameters{.blades = blades, .rotation = 0.23F, .roundness = roundness, .obstruction = obstruction, .squeeze = squeeze, .circumradius = 1.0F};
    };
    const auto iris = GENERATE_COPY(shaped(5, 0.0F, 0.0F, 1.0F), shaped(6, 0.0F, 0.3F, 1.5F), shaped(7, 1.0F, 0.4F, 2.0F), shaped(5, 0.5F, 0.2F, 1.3F), shaped(5, 1.0F, 0.0F, 1.0F));
    CAPTURE(iris.blades, iris.roundness, iris.obstruction, iris.squeeze);
    constexpr std::size_t side = 256;
    constexpr std::size_t boxes = 16;
    constexpr double box = 0.5;
    constexpr double radius = 2.5;
    const auto points = with_image(side, side, [&](const Image& image) { return image.pass("iris_points", {}, {image.uniform(iris)}); });
    const auto bend = double{iris.roundness};
    const double half_chord = bend * std::sin(std::numbers::pi / iris.blades);
    const double segment = bend > 0.0 ? (std::asin(half_chord) - half_chord * std::sqrt(1.0 - half_chord * half_chord)) / (bend * bend) : 0.0;
    const double unobstructed = iris.blades * (0.5 * std::sin(2.0 * std::numbers::pi / iris.blades) + segment);
    const double area = unobstructed * radius * radius * (1.0 - std::pow(double{iris.obstruction}, 2.0)) / double{iris.squeeze};
    std::vector<double> drawn(boxes * boxes);
    std::ranges::for_each(points, [&](const std::array<float, 4>& point) {
        const auto cell = [](float at) static { return static_cast<std::size_t>(std::clamp(std::floor(double{at} * radius / box) + boxes / 2.0, 0.0, boxes - 1.0)); };
        drawn[cell(point[0]) * boxes + cell(point[1])] += area / static_cast<double>(points.size());
    });
    const auto away = [&](std::size_t at) {
        const auto along = [](std::size_t place, double stretch) static {
            const double first = stretch * box * (static_cast<double>(place) - boxes / 2.0);
            const double last = first + stretch * box;
            return std::array{first * last > 0.0 ? std::min(std::abs(first), std::abs(last)) : 0.0, std::max(std::abs(first), std::abs(last))};
        };
        const auto across = along(at / boxes, double{iris.squeeze});
        const auto down = along(at % boxes, 1.0);
        return std::array{std::hypot(across[0], down[0]), std::hypot(across[1], down[1])};
    };
    const auto holds = [&](std::predicate<std::size_t> auto counts, double expected) {
        const double stratum = std::sqrt(area) / side;
        const auto places = std::views::indices(drawn.size()) | std::views::filter(counts) | std::ranges::to<std::vector>();
        CAPTURE(expected, places.size());
        CHECK(!places.empty());
        CHECK(std::ranges::all_of(places, [&](std::size_t at) { return std::abs(drawn[at] - expected) <= 4.0 * box * stratum + 1e-6; }));
    };
    holds([&](std::size_t at) { return away(at)[0] >= double{iris.obstruction} * radius - 1e-6 && away(at)[1] <= radius * std::cos(std::numbers::pi / iris.blades); }, box * box);
    holds([&](std::size_t at) { return away(at)[0] >= radius; }, 0.0);
}

}
