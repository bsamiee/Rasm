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
#include <cstdint>
#include <ranges>
#include <vector>

#include "../image.hpp"
#include "catch2/tolerance.hpp"

extern "C" {
#include "graphics/imaging/color/gamuts.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("ACES gamut compression maps the published limits to the gamut boundary and preserves neutral light", "[gpu][color]") {
    const auto inverted = GENERATE(0U, 1U);
    const auto scale = [](double threshold, double limit) { return float(std::pow(std::pow(1 - threshold, -1.2) - std::pow(limit - threshold, -1.2), -1 / 1.2)); };
    const Gamut_compression_parameters settings{
        .threshold = {.x = 0.815F, .y = 0.803F, .z = 0.880F}, .scale = {.x = scale(0.815, 1.147), .y = scale(0.803, 1.264), .z = scale(0.880, 1.312)}, .power = 1.2F, .inverted = inverted
    };
    const auto exposure = GENERATE(0.25F, 1.0F, 4.0F);
    CAPTURE(inverted, exposure);
    const auto levels = [=](bool compressed) {
        const auto at_limit = [&](float limit) { return compressed ? 0.0F : exposure * (1 - limit); };
        return std::array{
            std::array{at_limit(1.147F), exposure, at_limit(1.312F), 1.0F},
            std::array{exposure, at_limit(1.264F), exposure / 2, 0.5F},
            std::array{exposure, exposure, exposure, 1.0F},
            std::array{-exposure, -exposure, -exposure, 0.25F},
            std::array{0.0F, 0.0F, 0.0F, 1.0F}
        };
    };
    const auto expected = levels(inverted == 0);
    const Image image{.extent = MTLSizeMake(expected.size(), 1, 1)};
    const auto actual = image.color_program("gamut_compression", settings, levels(inverted != 0));
    CHECK_THAT(actual | std::views::join, Catch::Matchers::RangeEquals(expected | std::views::join, test::Tolerance{2e-6, 3e-4}));
}

TEST_CASE("Inverse compression leaves a channel outside its asymptote alone while expanding an in-range neighbor", "[gpu][color]") {
    constexpr Gamut_compression_parameters settings{.threshold = {.x = 0.5F, .y = 0.5F, .z = 0.5F}, .scale = {.x = 0.5F, .y = 0.5F, .z = 0.5F}, .power = 1, .inverted = 1};
    const auto red = GENERATE(-1.0F, 0.0F);
    const Image image{.extent = MTLSizeMake(1, 1, 1)};
    const auto actual = image.color_program("gamut_compression", settings, std::views::single(std::array{red, 1.0F, 0.25F, 1.0F}));
    CHECK_THAT(actual.front(), Catch::Matchers::RangeEquals(std::array{red, 1.0F, 0.0F, 1.0F}, test::Tolerance{2e-6}));
}

}
