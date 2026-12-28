#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <functional>
#include <numeric>

#include "metal/image.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/analysis/reference_lighting.h"
}

namespace imaging {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

struct Spot {
    double across;
    double up;
    double sharpness;
    double intensity;
};

constexpr std::array seventh_draw{
    Spot{.across = 0.059766471, .up = 0.030157030, .sharpness = 0.967402518, .intensity = 0.629895031},
    Spot{.across = 0.896307111, .up = 0.102429986, .sharpness = 0.033992052, .intensity = 0.516571641}
};

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Seed 7 puts its dapples where every host puts them, under the shade of a blind, a rim and a vignette", "[gpu][analysis]") {
    constexpr std::size_t width = 7;
    constexpr std::size_t height = 6;
    constexpr imaging_reference_lighting lighting{
        .tint = {.color = {.x = 1.0F, .y = 0.5F, .z = 0.25F}},
        .level = 0.1F,
        .gradient = {.x = 0.5F, .y = -0.25F},
        .vignette = 0.4F,
        .rim = {.amount = 0.8F, .radius = 0.75F, .falloff = 2.0F, .gel = {.color = {.x = 0.0F, .y = 1.0F, .z = 0.5F}}},
        .blinds = {.slats = 1.5F, .shade = 0.25F},
        .dapples = {.count = 2, .seed = 7, .sharpness = 8.0F, .sharpness_spread = 14.0F, .intensity = 0.3F, .intensity_spread = 0.5F},
    };
    const auto squared = [](double across, double up) static { return (across * across) + (up * up); };
    const auto expected = [=](std::size_t column, std::size_t row) {
        const double x = (((2.0 * static_cast<double>(column)) + 1.0) / static_cast<double>(width)) - 1.0;
        const double y = 1.0 - (((2.0 * static_cast<double>(row)) + 1.0) / static_cast<double>(height));
        const double spots = std::transform_reduce(seventh_draw.begin(), seventh_draw.end(), 0.0, std::plus<>{}, [=](const Spot& spot) {
            return (0.3 + (0.5 * spot.intensity)) * std::exp(-(8.0 + (14.0 * spot.sharpness)) * squared(x - ((2.0 * spot.across) - 1.0), y - ((2.0 * spot.up) - 1.0)));
        });
        const double even = 0.1 + std::max((0.25 * (x + 1.0)) - (0.125 * (y + 1.0)), 0.0) + spots;
        const double lamp = 0.9 * std::exp(-1.5 * squared(x - 0.5, y + 0.25));
        const double phase = std::fmod((0.75 * y) + 2.0, 1.0);
        const double shade = phase > 0.0 && phase < 0.5 ? 1.0 : 0.25;
        const double reach = squared(x, y);
        const double rim = 0.8 * std::pow(std::max(std::sqrt(reach) - 0.75, 0.0), 2.0);
        const double kept = 1.0 - (0.4 * std::min(reach, 1.0));
        return std::array{
            static_cast<float>(kept * shade * (even + (0.2 * lamp))),
            static_cast<float>(kept * ((shade * ((0.5 * even) + (0.4 * lamp))) + rim)),
            static_cast<float>(kept * ((shade * ((0.25 * even) + (0.6 * lamp))) + (0.5 * rim))),
            1.0F
        };
    };
    with_image(width, height, [&](const Image& image) {
        const auto lamps = image.plane(std::array{std::array{0.5F, -0.25F, 1.5F, 0.9F}, std::array{0.2F, 0.4F, 0.6F, 0.0F}, std::array<float, 4>{}}, 3);
        const auto drawn = image.pass("imaging_reference_picture", {lamps}, {image.uniform(lighting)});
        image.each_pixel(drawn, [&](std::size_t column, std::size_t row, const std::array<float, 4>& pixel) {
            CAPTURE(column, row);
            CHECK_THAT(pixel, Catch::Matchers::RangeEquals(expected(column, row), test::Tolerance{.absolute = 2e-5, .relative = 2e-5}));
        });
    });
}

}
