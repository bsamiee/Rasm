#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <array>
#include <ranges>

#include "../image.hpp"
#include "catch2/tolerance.hpp"

extern "C" {
#include "graphics/imaging/color/tone.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Hable's filmic curve maps light below black to black and the white point to one", "[gpu][color]") {
    const Image image{.extent = MTLSizeMake(1, 1, 1)};
    const Tone_curve_hable_parameters settings{.statistic = {}, .tone_curve = {.preserve_hue = 0}, .white = 11.2F, .a = 0.15F, .b = 0.5F, .c = 0.1F, .d = 0.2F, .e = 0.02F, .f = 0.3F};
    const auto actual = image.color_program("tone_curve_hable", settings, std::views::single(std::array{-0.125F, 11.2F, -1.0F, 0.5F})).front();
    CHECK_THAT(actual, Catch::Matchers::RangeEquals(std::array{0.0F, 1.0F, 0.0F, 0.5F}, test::Tolerance{1e-6, 1e-6}));
}

}
