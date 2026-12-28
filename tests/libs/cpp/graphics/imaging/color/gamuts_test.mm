#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <ranges>

#include "metal/image.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/color/gamuts.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("ACES gamut compression maps the published limits to the gamut boundary and preserves neutral light", "[gpu][color]") {
    const auto inverted = GENERATE(0U, 1U);
    constexpr std::array thresholds{0.815, 0.803, 0.880};
    constexpr std::array limits{1.147, 1.264, 1.312};
    constexpr double power = 1.2;
    const auto scale = [](double threshold, double limit) static { return float(std::pow(std::pow(1 - threshold, -power) - std::pow(limit - threshold, -power), -1 / power)); };
    const Gamut_compression_parameters settings{
        .threshold = {.x = float(thresholds[0]), .y = float(thresholds[1]), .z = float(thresholds[2])},
        .scale = {.x = scale(thresholds[0], limits[0]), .y = scale(thresholds[1], limits[1]), .z = scale(thresholds[2], limits[2])},
        .power = float(power),
        .inverted = inverted
    };
    const auto exposure = GENERATE(0.25F, 1.0F, 4.0F);
    CAPTURE(inverted, exposure);
    const auto levels = [=](bool compressed) {
        const auto at_limit = [&](std::size_t channel) { return compressed ? 0.0F : exposure * (1 - float(limits[channel])); };
        return std::array{
            std::array{at_limit(0), exposure, at_limit(2), 1.0F},
            std::array{exposure, at_limit(1), exposure / 2, 0.5F},
            std::array{exposure, exposure, exposure, 1.0F},
            std::array{-exposure, -exposure, -exposure, 0.25F},
            std::array{0.0F, 0.0F, 0.0F, 1.0F}
        };
    };
    const auto expected = levels(inverted == 0);
    const auto actual = transform_row("imaging_gamut_compression", settings, levels(inverted != 0));
    CHECK_THAT(actual | std::views::join, Catch::Matchers::RangeEquals(expected | std::views::join, test::Tolerance{2e-6, 3e-4}));
}

TEST_CASE("Inverse compression leaves a channel outside its asymptote alone while expanding an in-range neighbor", "[gpu][color]") {
    constexpr Gamut_compression_parameters settings{.threshold = {.x = 0.5F, .y = 0.5F, .z = 0.5F}, .scale = {.x = 0.5F, .y = 0.5F, .z = 0.5F}, .power = 1, .inverted = 1};
    const auto red = GENERATE(-1.0F, 0.0F);
    const auto actual = transform_row("imaging_gamut_compression", settings, std::views::single(std::array{red, 1.0F, 0.25F, 1.0F}));
    CHECK_THAT(actual.front(), Catch::Matchers::RangeEquals(std::array{red, 1.0F, 0.0F, 1.0F}, test::Tolerance{2e-6}));
}

TEST_CASE("Distinct Display P3 reds stay apart inside the sRGB edge, and the inverse returns them", "[gpu][color]") {
    constexpr auto reds = std::to_array<std::array<float, 4>>({{0.6F, 0.02F, 0.02F, 1}, {0.6F, 0.05F, 0.05F, 1}, {0.6F, 0.1F, 0.1F, 1}, {0.5F, 0.5F, 0.5F, 1}});
    Imaging_gamut_fit fit{.source = display_p3_gamut, .target = rec709_gamut, .onset = 0.8F, .peak = 1, .inverted = 0};
    const auto fitted = transform_row("imaging_gamut_fit", fit, reds);
    std::ranges::for_each(fitted | std::views::join, [](float channel) static { CHECK((channel >= -1e-4F && channel <= 1.0F)); });
    CHECK(fitted[0][1] < fitted[1][1]);
    CHECK(fitted[1][1] < fitted[2][1]);
    fit.inverted = 1;
    CHECK_THAT(transform_row("imaging_gamut_fit", fit, fitted) | std::views::join, Catch::Matchers::RangeEquals(reds | std::views::join, test::Tolerance{1e-3, 1e-2}));
}

}
