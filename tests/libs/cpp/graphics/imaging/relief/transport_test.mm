#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <functional>
#include <numbers>
#include <ranges>

#include "catch2/tolerance.hpp"
#include "passes.hpp"

extern "C" {
#include "graphics/imaging/relief/layering.h"
#include "graphics/imaging/relief/transport.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Water follows the relief and the lean of the wall, slower where neither is steep", "[gpu][relief]") {
    with_image(8U, 8U, [](const Image& image) static {
        constexpr auto rise = std::array{0.5, -0.25};
        constexpr auto drift = std::array{0.25, 1.0};
        constexpr double steepness = 0.5;
        const Relief_downslope settings{
            .domain = {.texel_size = {0.5F, 0.25F}, .across = metal_wrap_mode_code_clamp, .down = metal_wrap_mode_code_clamp},
            .drift = {static_cast<float>(drift[0]), static_cast<float>(drift[1])},
            .radius = 0.0F,
            .steepness = static_cast<float>(steepness)
        };
        const auto plane = image.plane(8U, 8U, [&](std::size_t x, std::size_t y) {
            return std::array{static_cast<float>((rise[0] * 0.5 * static_cast<double>(x)) + (rise[1] * 0.25 * static_cast<double>(y))), 0.0F, 0.0F, 1.0F};
        });
        const auto pull = std::array{drift[0] - rise[0], drift[1] - rise[1]};
        const auto speed = 1.0 / (std::hypot(pull[0], pull[1]) + steepness);
        image.each_pixel(image.pass("relief_downslope", {plane}, {image.uniform(settings)}), [&](std::size_t x, std::size_t y, const auto& observed) {
            const bool inside = std::min(x, y) > 0U && std::max(x, y) < 7U;
            CAPTURE(x, y);
            CHECK((!inside || (std::abs(double{observed[0]} - (pull[0] * speed)) < 1e-5 && std::abs(double{observed[1]} - (pull[1] * speed)) < 1e-5)));
        });
    });
}

TEST_CASE("Flow carries a load over the seam, along or across itself, and fades it by the meters it moved", "[gpu][relief]") {
    constexpr auto side = 24UZ;
    constexpr auto reach = 10U;
    constexpr auto line = 20UZ;
    const auto carried = GENERATE(transport_code_average, transport_code_highest, transport_code_lowest);
    const bool turned = GENERATE(false, true);
    with_image(side, side, [&](const Image& image) {
        constexpr double decay = 4.0;
        constexpr float pace = 0.5F;
        const float mark = carried == transport_code_lowest ? -1.0F : 1.0F;
        const Relief_passes passes{image};
        const auto source = image.plane(side, side, [&](std::size_t, std::size_t y) { return std::array{7.0F, y == line ? mark : 0.0F, 0.0F, 1.0F}; });
        const Relief_transport settings{
            .domain = {.texel_size = {1.0F, 1.0F}, .across = metal_wrap_mode_code_periodic, .down = metal_wrap_mode_code_periodic},
            .angle = turned ? std::numbers::pi_v<float> / 2.0F : 0.0F,
            .distance = static_cast<float>(reach) / pace,
            .decay = static_cast<float>(decay),
            .steps = reach,
            .channel = 1U,
            .carried = carried
        };
        const auto moved = passes.target();
        const std::array steps{step("relief_transport",
            image.extent,
            {{.index = 0U, .texture = moved},
                {.index = 8U, .texture = source},
                {.index = 16U, .texture = image.solid({0.0F, pace, 0.0F, 1.0F}, side, side)},
                {.index = 17U, .texture = image.solid({0.0F, 1.0F, 0.0F, 1.0F}, side, side)}},
            {{.index = 0U, .buffer = image.uniform(settings)}})};
        const auto weight = [](std::size_t below) static { return std::exp(-static_cast<double>(below) / decay); };
        const auto mass = carried == transport_code_average && !turned ? std::ranges::fold_left(std::views::indices(std::size_t{reach} + 1UZ) | std::views::transform(weight), 0.0, std::plus{}) : 1.0;
        image.each_pixel(image.read(moved, steps), [&](std::size_t x, std::size_t y, const auto& observed) {
            const auto below = (y + side - line) % side;
            const double expected = below <= (turned ? 0U : reach) ? weight(below) / mass : 0.0;
            CAPTURE(x, y, turned, static_cast<int>(carried));
            CHECK_THAT(observed[1], Catch::Matchers::WithinAbs(double{mark} * expected, 2e-3));
            CHECK_THAT(observed[0], Catch::Matchers::WithinAbs(7.0, 1e-4));
        });
    });
}

TEST_CASE("The higher layer shows with all its properties, layers that meet share both and darken, and one over nothing shows whole", "[gpu][relief]") {
    const float gap = GENERATE(-1.0F, 0.0F, 1.0F);
    const float held = GENERATE(0.0F, 1.0F);
    with_image(8U, 8U, [&](const Image& image) {
        const Relief_passes passes{image};
        const auto ground = image.plane(8U, 8U, [held](std::size_t x, std::size_t) { return std::array{static_cast<float>(x), 0.2F, 0.0F, held}; });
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
            const double parted = 8.0 - (2.0 * rise) + (20.0 * double{gap});
            const bool above = held == 0.0F || parted > 0.0;
            const bool meeting = held > 0.0F && parted == 0.0;
            const double shade = double{held} * (0.5 - (0.5 / std::hypot(1.0, std::max(0.0, 2.0 - (std::abs(parted) / double{settings.radius})))));
            const double share = meeting ? 0.5 : above ? 1.0 : 0.0;
            const double height = meeting ? 4.0625 : above ? 8.0 - rise + (20.0 * double{gap}) : rise;
            const double roughness = std::pow(((1.0 - share) * std::pow(0.2, 4.0)) + (share * std::pow(0.8, 4.0)), 0.25);
            CAPTURE(gap, held, x, y);
            CHECK_THAT(observed, Catch::Matchers::RangeEquals(std::array{height, roughness, share, 1.0}, test::Tolerance{1e-5}));
            CHECK_THAT(color[at], Catch::Matchers::RangeEquals(std::array{1.0 - share, 0.0, share, 1.0}, test::Tolerance{1e-5}));
            CHECK_THAT(sky[at][3], Catch::Matchers::WithinAbs(1.0 - shade, 1e-5));
        });
    });
}

}
