#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <array>
#include <cmath>
#include <ranges>
#include <span>

#include "metal/image.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/color/gamuts.h"
#include "graphics/shading/color/spaces.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("The limits ACES publishes for its reference gamut compression land on the gamut boundary, and the inverse returns them", "[gpu][color]") {
    constexpr std::array thresholds{0.815, 0.803, 0.880};
    constexpr std::array limits{1.147, 1.264, 1.312};
    constexpr double power = 1.2;
    const auto scale = [](double threshold, double limit) static { return float((limit - threshold) / std::pow(std::pow((1 - threshold) / (limit - threshold), -power) - 1, 1 / power)); };
    const auto inverted = GENERATE(0U, 1U);
    const auto exposure = GENERATE(0.25F, 4.0F);
    CAPTURE(inverted, exposure);
    const Gamut_compression_parameters settings{
        .threshold = {.x = float(thresholds[0]), .y = float(thresholds[1]), .z = float(thresholds[2])},
        .scale = {.x = scale(thresholds[0], limits[0]), .y = scale(thresholds[1], limits[1]), .z = scale(thresholds[2], limits[2])},
        .power = float(power),
        .inverted = inverted
    };
    const auto colors = [exposure](double red, double green, double blue) {
        const auto lit = [exposure](double level) { return float(double(exposure) * level); };
        return std::to_array<std::array<float, 4>>(
            {{lit(red), lit(1), lit(blue), 1}, {lit(1), lit(green), lit(0.5), 0.5F}, {lit(1), lit(1), lit(1), 1}, {lit(-1), lit(-1), lit(-1), 1}, {0, 0, 0, 1}, {lit(-2), lit(1), lit(blue), 1}});
    };
    const auto wide = colors(1 - limits[0], 1 - limits[1], 1 - limits[2]);
    const auto compressed = colors(0, 0, 0);
    const auto rows = inverted == 0U ? 5UZ : 6UZ;
    const auto from = std::span{inverted == 0U ? wide : compressed}.first(rows);
    const auto to = std::span{inverted == 0U ? compressed : wide}.first(rows);
    CHECK_THAT(transform_row("imaging_gamut_compression", settings, from) | std::views::join, Catch::Matchers::RangeEquals(to | std::views::join, test::Tolerance{2e-6, 3e-4}));
}

}
