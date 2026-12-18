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
#include <limits>
#include <ranges>
#include <vector>

#include "../image.hpp"
#include "catch2/tolerance.hpp"

extern "C" {
#include "graphics/imaging/color/overlays.h"
}

namespace imaging {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::array subject{0.75F, 0.25F, 0.5F, 1.0F};
constexpr std::array red{1.0F, 0.0F, 0.0F, 1.0F};
constexpr std::array blue{0.0F, 0.0F, 1.0F, 1.0F};
constexpr std::array green{0.0F, 1.0F, 0.0F, 1.0F};

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Quarter-size light places a signed isoline at the interpolated stop and hatches only the burnt side", "[gpu][color]") {
    const auto stops = GENERATE(-2, 0, 2);
    CAPTURE(stops);
    constexpr float reference = 0.24F;
    const Image image{.extent = MTLSizeMake(8, 4, 1)};
    const auto exposure = [stops](float fraction) {
        const float light = std::ldexp(reference * fraction, stops);
        return std::array{light, light, light, 1.0F};
    };
    const auto light = image.plane(std::array{exposure(0.625F), exposure(1.625F)}, 2);
    const auto above = image.plane(std::views::single(red), 1);
    const auto below = image.plane(std::views::single(blue), 1);
    const auto burn = image.plane(std::views::single(green), 1);
    const Contours_parameters settings{
        .light = {light.gpuResourceID._impl},
        .above = {above.gpuResourceID._impl},
        .below = {below.gpuResourceID._impl},
        .burn = {burn.gpuResourceID._impl},
        .luminance = {.x = 0.25F, .y = 0.25F, .z = 0.5F},
        .step = 2,
        .burn_stops = static_cast<float>(stops) + 0.5F,
        .saturation = 0,
        .dim = 0.5F,
        .line_width = 1,
        .zero_width = 0.5F,
        .line_opacity = {0.5F, 0.5F},
        .hatch_pitch = 4,
        .burn_opacity = 0.75F,
        .hatch_geometry = {.turn = 0.0F, .duty = 0.5F, .phase = 0.0F, .filter_width = 0.0F},
        .reference_light = reference
    };
    const auto actual = image.color_program("contours", settings, std::vector(32, subject), {light, above, below, burn});
    std::ranges::for_each(std::views::indices(32UZ), [&](std::size_t pixel) {
        const auto x = pixel % 8;
        const auto y = pixel / 8;
        const bool stripe = (x + y) % 4 == 0 || (x + y) % 4 == 3;
        const auto ink = x == 3 ? (stops > 0 ? red : blue) : green;
        const float coverage = x == 3 ? (stops == 0 ? 0.25F : 0.5F) : x >= 5 && stripe ? 0.75F : 0.0F;
        const std::array expected{std::lerp(0.25F, ink[0], coverage), std::lerp(0.25F, ink[1], coverage), std::lerp(0.25F, ink[2], coverage), 1.0F};
        CAPTURE(x, y);
        CHECK_THAT(actual[pixel], Catch::Matchers::RangeEquals(expected, test::Tolerance{3e-6}));
    });
}

TEST_CASE("Isolation traces the caller's coverage boundary and leaves the interior hatched", "[gpu][color]") {
    constexpr std::size_t side = 9;
    constexpr float boundary = 0.375F;
    const Image image{.extent = MTLSizeMake(side, side, 1)};
    const auto distance = [](std::size_t pixel) static { return std::max(std::abs(static_cast<int>(pixel % side) - 4), std::abs(static_cast<int>(pixel / side) - 4)); };
    const auto mask_values = std::views::indices(side * side)
                             | std::views::transform([&](std::size_t pixel) { return std::array{pixel == 40 ? boundary : static_cast<float>(distance(pixel) <= 2), 0.0F, 0.0F, 1.0F}; })
                             | std::ranges::to<std::vector>();
    const auto mask = image.plane(mask_values, side);
    const auto outline = image.plane(std::views::single(red), 1);
    const auto hatch = image.plane(std::views::single(blue), 1);
    const Isolation_parameters settings{
        .mask = {mask.gpuResourceID._impl},
        .outline = {outline.gpuResourceID._impl},
        .hatch = {hatch.gpuResourceID._impl},
        .luminance = {.x = 0.25F, .y = 0.25F, .z = 0.5F},
        .saturation = 0,
        .dim = 0.5F,
        .line_width = 1,
        .outline_opacity = 1,
        .hatch_pitch = 4,
        .hatch_opacity = 1,
        .boundary = boundary,
        .hatch_geometry = {.turn = 0.0F, .duty = 0.5F, .phase = 0.0F, .filter_width = 0.0F}
    };
    const auto actual = image.color_program("isolation", settings, std::vector(side * side, subject), {mask, outline, hatch});
    std::ranges::for_each(std::views::indices(side * side), [&](std::size_t pixel) {
        const auto ring = distance(pixel);
        const auto diagonal = (pixel % side + pixel / side) % 4;
        const auto interior = diagonal == 0 || diagonal == 3 ? blue : subject;
        const auto expected = ring == 4 ? std::array{0.25F, 0.25F, 0.25F, 1.0F} : ring == 1 ? interior : red;
        CAPTURE(pixel, ring);
        CHECK_THAT(actual[pixel], Catch::Matchers::RangeEquals(expected, test::Tolerance{1e-6}));
    });
}

}
