#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>

#include "../image.hpp"
#include "catch2/tolerance.hpp"

extern "C" {
#include "graphics/imaging/optics/outlines.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Earlier contour claims retain priority as later strokes ink each pixel by its overlap with the local width", "[gpu][optics]") {
    const auto first = GENERATE(0U, 1U);
    CAPTURE(first);
    constexpr NSUInteger width = 7;
    constexpr NSUInteger height = 3;
    with_image(width, height, [&](const Image& image) {
        const auto mask = image.plane(std::array{std::array<float, 4>{}, std::array{0.5F, 0.0F, 0.0F, 1.0F}, std::array{1.0F, 0.0F, 0.0F, 1.0F}}, 1);
        const auto seeds = image.plane(width, height, [](NSUInteger, NSUInteger y) static { return std::array{3.0F, static_cast<float>(y), -1.0F, -1.0F}; });
        const auto layer = image.solid({0.0F, 0.25F, 0.0F, 0.25F}, width, height);
        const auto ink = image.solid({1.0F, 0.0F, 0.0F, 1.0F});
        Outlines_parameters settings{};
        settings.pixels = {.coverage = std::bit_cast<metal_table_texture>(mask.gpuResourceID), .value = 4, .least = 0.125F};
        settings.first = first;
        const auto actual = image.pass("outlines", {seeds, layer, ink, ink, layer}, {image.uniform(settings)}, {mask});
        image.each_pixel(actual, [&](NSUInteger x, NSUInteger y, const auto& texel) {
            CAPTURE(x, y);
            const float distance = std::abs(static_cast<float>(x) - 3);
            const float half = 2 * std::lerp(0.125F, 1.0F, 0.5F * static_cast<float>(y));
            const float coverage = std::clamp(std::min(half, distance + 0.5F) - std::max(-half, distance - 0.5F), 0.0F, 1.0F);
            const float prior = first == 0 ? 0.25F : 0.0F;
            const float inked = coverage * (1 - prior);
            CHECK_THAT(texel, Catch::Matchers::RangeEquals(std::array{inked, prior, 0.0F, inked + prior}, test::Tolerance{1e-6}));
        });
    });
}

}
