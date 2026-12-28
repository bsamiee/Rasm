#import <Metal/MTLPixelFormat.h>
#import <Metal/MTLTexture.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <array>
#include <cstddef>
#include <span>

#include "metal/image.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/painting/kuwahara.h"
#include "graphics/imaging/painting/region_mask.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Circular sectors spread a point only within the local radius and preserve its coverage", "[gpu][optics]") {
    constexpr int side = 9;
    with_image(side, side, [](const Image& image) static {
        const auto point = [](std::size_t x, std::size_t y) static {
            const bool center = x == side / 2 && y == side / 2;
            const float alpha = center ? 1.0F : 0.25F;
            return std::array{static_cast<float>(center), 0.5F * alpha, 0.0F, alpha};
        };
        const auto mask = image.plane(side, 1, [](std::size_t x, std::size_t) static { return std::array{static_cast<float>(x >= side / 2), 0.0F, 0.0F, 1.0F}; });
        constexpr float radius = 2.25F;
        const imaging_kuwahara settings{.radius = radius / side, .sharpness = 1.0F};
        const auto actual = image.pass("imaging_kuwahara_flatten",
            {image.plane(side, side, point), image.solid({}, side, side), mask},
            {image.uniform(settings)},
            {},
            {},
            {{.index = region_constant_numbers, .value = 0U}, {.index = region_constant_labels, .value = 0U}});
        image.each_pixel(actual, [&](std::size_t column, std::size_t row, const std::array<float, 4>& texel) {
            const int x = static_cast<int>(column) - side / 2;
            const int y = static_cast<int>(row) - side / 2;
            const auto source = point(column, row);
            CAPTURE(x, y);
            CHECK((texel[0] > 0) == (x >= 0 && static_cast<float>(x * x + y * y) <= radius * radius));
            CHECK(texel[0] < 1);
            CHECK_THAT(std::span{texel}.last<3>(), Catch::Matchers::RangeEquals(std::span{source}.last<3>(), test::Tolerance{1e-6}));
        });
    });
}

}
