#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <ranges>
#include <vector>

#include "../image.hpp"
#include "catch2/tolerance.hpp"

extern "C" {
#include "graphics/imaging/procedural/patterns.h"
}

namespace imaging {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr NSUInteger texture_limit = 16384;

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Color fields of as many like points as a table holds paint their color everywhere at a falloff that underflows every far weight", "[gpu][procedural]") {
    constexpr float lightness = 0.5F;
    const Image image{.extent = MTLSizeMake(16, 16, 1)};
    const auto points = std::views::indices(texture_limit) | std::views::transform([](NSUInteger at) {
        const NSUInteger point = at / 2U;
        return at % 2U == 0U ? std::array{static_cast<float>((point * 37U) % 101U) / 101.0F, static_cast<float>((point * 53U) % 97U) / 97.0F, 0.0F, 0.0F} : std::array{lightness, 0.0F, 0.0F, 1.0F};
    }) | std::ranges::to<std::vector>();
    const Color_field_layer settings{.falloff = 1.0e4F, .grain = 0.0F, .hue = 0.0F, .seed = {}};
    const auto actual = test::metal::rgba32f_pass(image.gpu,
        {.entry = "color_field_layer",
            .grid = image.extent,
            .buffers = {{.index = 0, .buffer = checked(image.gpu.upload(std::array{settings}))}},
            .textures = {{.index = 1, .texture = image.plane(points, texture_limit)}}});
    const float gray = lightness * lightness * lightness;
    std::ranges::for_each(
        actual, [gray](const std::array<float, 4>& texel) { CHECK_THAT(texel, Catch::Matchers::RangeEquals(std::array{gray, gray, gray, 1.0F}, test::Tolerance{.absolute = 0.0, .relative = 1e-3})); });
}

}
