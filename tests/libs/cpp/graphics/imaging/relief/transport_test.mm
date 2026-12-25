#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <numbers>

#include "catch2/tolerance.hpp"
#include "passes.hpp"

extern "C" {
#include "graphics/imaging/relief/layering.h"
#include "graphics/imaging/relief/transport.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Drift carries a load down a wall over the seam and fades it by distance", "[gpu][relief]") {
    constexpr auto side = 24UZ;
    constexpr auto reach = 10U;
    constexpr auto line = 20UZ;
    const auto carried = GENERATE(transport_code_highest, transport_code_lowest);
    const bool turned = GENERATE(false, true);
    with_image(side, side, [&](const Image& image) {
        constexpr double decay = 4.0;
        const float mark = carried == transport_code_highest ? 1.0F : -1.0F;
        const Relief_passes passes{image};
        const auto source = image.plane(side, side, [&](std::size_t, std::size_t y) { return std::array{7.0F, y == line ? mark : 0.0F, 0.0F, 1.0F}; });
        const Relief_transport settings{.domain = {.texel_size = {1.0F, 1.0F}, .across = metal_wrap_mode_code_periodic, .down = metal_wrap_mode_code_periodic},
            .drift = {0.0F, 1.0F},
            .angle = turned ? std::numbers::pi_v<float> / 2.0F : 0.0F,
            .distance = static_cast<float>(reach),
            .decay = static_cast<float>(decay),
            .radius = 1.0F,
            .steepness = 0.0F,
            .steps = reach,
            .channel = 1U,
            .carried = carried};
        const auto moved = passes.target();
        const std::array steps{step("relief_transport",
            image.extent,
            {{.index = 0U, .texture = moved}, {.index = 8U, .texture = source}, {.index = 16U, .texture = image.solid({0.0F, 0.0F, 0.0F, 1.0F}, side, side)}, {.index = 17U, .texture = image.solid({0.0F, 1.0F, 0.0F, 1.0F}, side, side)}},
            {{.index = 0U, .buffer = image.uniform(settings)}})};
        image.each_pixel(image.read(moved, steps), [&](std::size_t x, std::size_t y, const auto& observed) {
            const auto below = (y + side - line) % side;
            const double expected = below == 0U ? 1.0 : !turned && below <= reach ? std::exp(-static_cast<double>(below) / decay) : 0.0;
            CAPTURE(x, y, turned);
            CHECK_THAT(observed[1], Catch::Matchers::WithinAbs(mark * expected, 2e-3));
            CHECK_THAT(observed[0], Catch::Matchers::WithinAbs(7.0, 1e-4));
        });
    });
}

TEST_CASE("The higher layer shows with all its properties, and layers that meet share both and darken", "[gpu][relief]") {
    const float gap = GENERATE(-1.0F, 0.0F, 1.0F);
    with_image(8U, 8U, [&](const Image& image) {
        const Relief_passes passes{image};
        const auto ground = image.plane(8U, 8U, [](std::size_t x, std::size_t) static { return std::array{static_cast<float>(x), 0.2F, 0.0F, 1.0F}; });
        const auto cover = image.plane(8U, 8U, [](std::size_t x, std::size_t) static { return std::array{8.0F - static_cast<float>(x), 0.8F, 1.0F, 1.0F}; });
        const Relief_layering settings{
            .domain = {.texel_size = {1.0F, 1.0F}, .across = metal_wrap_mode_code_clamp, .down = metal_wrap_mode_code_clamp}, .offset = 20.0F * gap, .transition = 0.5F, .radius = 2.0F
        };
        const auto open = image.solid({0.0F, 0.0F, 1.0F, 1.0F}, 8U, 8U);
        const std::array outputs{passes.target(), passes.target(), passes.target()};
        const std::array steps{step("relief_layering",
            image.extent,
            {{.index = 0U, .texture = outputs[0]},
                {.index = 1U, .texture = outputs[1]},
                {.index = 8U, .texture = ground},
                {.index = 9U, .texture = image.solid({1.0F, 0.0F, 0.0F, 1.0F}, 8U, 8U)},
                {.index = 16U, .texture = cover},
                {.index = 17U, .texture = image.solid({0.0F, 0.0F, 1.0F, 1.0F}, 8U, 8U)},
                {.index = 24U, .texture = image.solid({0.0F, 0.0F, 0.0F, 1.0F}, 8U, 8U)},
                {.index = 25U, .texture = outputs[2]},
                {.index = 26U, .texture = open},
                {.index = 27U, .texture = open}},
            {{.index = 0U, .buffer = image.uniform(settings)}})};
        const auto properties = image.read(outputs[0], steps);
        const auto color = checked(image.gpu.read_texture<std::array<float, 4>>(outputs[1]));
        const auto sky = checked(image.gpu.read_texture<std::array<float, 4>>(outputs[2]));
        image.each_pixel(properties, [&](std::size_t x, std::size_t y, const auto& observed) {
            const auto at = (y * 8U) + x;
            const auto rise = static_cast<double>(x);
            const bool above = gap > 0.0F || (gap == 0.0F && x < 4U);
            const bool meeting = gap == 0.0F && x == 4U;
            const double share = meeting ? 0.5 : above ? 1.0 : 0.0;
            const double height = meeting ? 4.0625 : above ? 8.0 - rise + (20.0 * double{gap}) : rise;
            const double roughness = std::pow(((1.0 - share) * std::pow(0.2, 4.0)) + (share * std::pow(0.8, 4.0)), 0.25);
            CAPTURE(gap, x, y);
            CHECK_THAT(observed, Catch::Matchers::RangeEquals(std::array{height, roughness, share, 1.0}, test::Tolerance{1e-5}));
            CHECK_THAT(color[at], Catch::Matchers::RangeEquals(std::array{1.0 - share, 0.0, share, 1.0}, test::Tolerance{1e-5}));
            CHECK(std::abs(sky[at][3] - (meeting ? 0.5 + (0.5 / std::sqrt(5.0)) : 1.0)) < (meeting ? 1e-5 : gap == 0.0F ? 0.3 : 1e-6));
        });
    });
}

}
