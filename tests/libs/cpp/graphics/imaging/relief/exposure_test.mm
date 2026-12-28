#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <limits>

#include "passes.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/relief/exposure.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A spherical pit sees the sky through its opening alone, equally from every point inside", "[gpu][relief]") {
    constexpr auto side = 96UZ;
    constexpr double rim = 24.0;
    const double depth = GENERATE(8.0, 16.0, 24.0);
    const auto [texel, slices] = GENERATE(table<double, std::uint32_t>({{1.0, 16U}, {1e-4, 16U}, {1.0, 1000U}}));
    with_image(side, side, [&](const Image& image) {
        const double radius = ((rim * rim) + (depth * depth)) / (2.0 * depth);
        const auto reach = [](std::size_t x, std::size_t y) static { return std::hypot(static_cast<double>(x) + 0.5 - (0.5 * side), static_cast<double>(y) + 0.5 - (0.5 * side)); };
        const auto heights = image.plane(side, side, [&](std::size_t x, std::size_t y) {
            const double at = std::min(reach(x, y), rim);
            return std::array{static_cast<float>(texel * (radius - depth - std::sqrt((radius * radius) - (at * at)))), 0.0F, 0.0F, 1.0F};
        });
        const auto pitch = static_cast<float>(texel);
        const Relief_domain domain{.texel_size = {pitch, pitch}, .across = metal_wrap_mode_code_clamp, .down = metal_wrap_mode_code_clamp};
        const Relief_exposure settings{.radius = 64.0F * pitch, .slices = slices, .steps = 24U};
        const auto sky = image.pass("relief_exposure", {heights}, {image.uniform(settings), image.uniform(domain)});
        image.each_pixel(sky, [&](std::size_t x, std::size_t y, const auto& observed) {
            const double at = reach(x, y);
            CAPTURE(depth, texel, slices, x, y);
            CHECK(((at > 0.7 * rim && at < 1.7 * rim) || std::abs(double{observed[3]} - (at < rim ? 1.0 - (depth / (2.0 * radius)) : 1.0)) < 0.045));
            CHECK((at > 2.0 || observed[2] > 0.999F));
            const double inward = ((double{observed[0]} * ((0.5 * side) - 0.5 - static_cast<double>(x))) - (double{observed[1]} * ((0.5 * side) - 0.5 - static_cast<double>(y)))) / at;
            CHECK((at < 0.4 * rim || at > 0.7 * rim || inward > 0.95 * double{std::hypot(observed[0], observed[1])}));
        });
    });
}

TEST_CASE("Sheets with nothing to hide the sky, no size or no height at a texel see all of it", "[gpu][relief]") {
    const auto [texel, radius, slices] = GENERATE(table<float, float, std::uint32_t>({{1.0F, 8.0F, 4U}, {1.0F, 0.0F, 4U}, {0.0F, 8.0F, 4U}, {1.0F, 8.0F, 0U}}));
    with_image(8U, 8U, [&](const Image& image) {
        const auto sheet = image.plane(8U, 8U, [](std::size_t x, std::size_t y) static { return std::array{x == 3U && y == 4U ? std::numeric_limits<float>::quiet_NaN() : 0.25F, 0.0F, 0.0F, 1.0F}; });
        const Relief_domain domain{.texel_size = {texel, texel}, .across = metal_wrap_mode_code_clamp, .down = metal_wrap_mode_code_periodic};
        const Relief_exposure settings{.radius = radius, .slices = slices, .steps = 8U};
        const auto sky = image.pass("relief_exposure", {sheet}, {image.uniform(settings), image.uniform(domain)});
        image.each_pixel(sky, [&](std::size_t x, std::size_t y, const auto& observed) {
            CAPTURE(texel, radius, slices, x, y);
            CHECK_THAT(observed, Catch::Matchers::RangeEquals(std::array{0.0, 0.0, 1.0, 1.0}, test::Tolerance{1e-5}));
        });
    });
}

TEST_CASE("Walls hide the sky through a periodic or mirrored edge and none stand past a clamped or empty one", "[gpu][relief]") {
    const auto [across, hidden] = GENERATE(
        table<metal_wrap_mode_code, bool>({{metal_wrap_mode_code_black, false}, {metal_wrap_mode_code_clamp, false}, {metal_wrap_mode_code_periodic, true}, {metal_wrap_mode_code_mirror, true}}));
    const bool turned = GENERATE(false, true);
    constexpr auto side = 16UZ;
    with_image(side, side, [&](const Image& image) {
        const auto walls = image.plane(side, side, [&](std::size_t x, std::size_t y) {
            const auto at = turned ? y : x;
            return std::array{at == 1U || at == 13U ? 1000.0F : 0.0F, 0.0F, 0.0F, 1.0F};
        });
        const Relief_domain domain{.texel_size = {1.0F, 1.0F}, .across = turned ? metal_wrap_mode_code_clamp : across, .down = turned ? across : metal_wrap_mode_code_clamp};
        const auto sky = image.pass("relief_exposure", {walls}, {image.uniform(Relief_exposure{.radius = 4.0F, .slices = 16U, .steps = 24U}), image.uniform(domain)});
        const auto seen = sky[turned ? ((side - 1U) * side) + (side / 2U) : ((side / 2U) * side) + side - 1U][3];
        CAPTURE(across, turned, seen);
        CHECK((seen < 0.4F) == hidden);
    });
}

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
