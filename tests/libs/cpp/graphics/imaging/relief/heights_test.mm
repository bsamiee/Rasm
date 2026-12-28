#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <array>
#include <cmath>
#include <cstddef>

#include "passes.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/relief/heights.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Principal curvatures of a quadric come back in order and point along the most convex", "[gpu][relief]") {
    const auto [first, second] = GENERATE(table<double, double>({{0.02, 0.0}, {0.02, 0.02}, {0.0, -0.02}, {-0.02, -0.02}, {0.02, -0.01}}));
    const double angle = GENERATE(0.0, 0.6);
    constexpr auto middle = 8UZ;
    constexpr auto side = 2UZ * middle + 1UZ;
    with_image(side, side, [&](const Image& image) {
        const auto heights = image.plane(side, side, [&](std::size_t x, std::size_t y) {
            const double u = static_cast<double>(x) - middle;
            const double v = static_cast<double>(y) - middle;
            const double across = (u * std::cos(angle)) + (v * std::sin(angle));
            const double down = (v * std::cos(angle)) - (u * std::sin(angle));
            return std::array{static_cast<float>(-0.5 * ((first * across * across) + (second * down * down))), 0.0F, 0.0F, 1.0F};
        });
        const Relief_domain domain{.texel_size = {1.0F, 1.0F}, .across = metal_wrap_mode_code_clamp, .down = metal_wrap_mode_code_clamp};
        const Relief_curvature settings{.radius = 1.0F};
        const auto [most, least, x, y] = image.pass("relief_curvature", {heights}, {image.uniform(settings), image.uniform(domain)})[(side * side) / 2];
        CAPTURE(first, second, angle);
        CHECK_THAT((std::array{most, least}), Catch::Matchers::RangeEquals(std::array{first, second}, test::Tolerance{1e-5}));
        CHECK((first - second < 1e-9 || std::abs((double{x} * std::cos(angle)) + (double{y} * std::sin(angle))) > 0.999));
    });
}

}
