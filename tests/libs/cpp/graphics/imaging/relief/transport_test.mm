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

#include "passes.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/relief/transport.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Water follows the relief and the lean of the wall, slower where neither is steep", "[gpu][relief]") {
    with_image(8U, 8U, [](const Image& image) static {
        constexpr auto rise = std::array{0.5, -0.25};
        constexpr auto drift = std::array{0.25, 1.0};
        constexpr double steepness = 0.5;
        const Relief_domain domain{.texel_size = {0.5F, 0.25F}, .across = metal_wrap_mode_code_clamp, .down = metal_wrap_mode_code_clamp};
        const Relief_downslope settings{.drift = {static_cast<float>(drift[0]), static_cast<float>(drift[1])}, .radius = 0.0F, .steepness = static_cast<float>(steepness)};
        const auto plane = image.plane(8U, 8U, [&](std::size_t x, std::size_t y) {
            return std::array{static_cast<float>((rise[0] * 0.5 * static_cast<double>(x)) + (rise[1] * 0.25 * static_cast<double>(y))), 0.0F, 0.0F, 1.0F};
        });
        const auto pull = std::array{drift[0] - rise[0], drift[1] - rise[1]};
        const auto speed = 1.0 / (std::hypot(pull[0], pull[1]) + steepness);
        image.each_pixel(image.pass("relief_downslope", {plane}, {image.uniform(settings), image.uniform(domain)}), [&](std::size_t x, std::size_t y, const auto& observed) {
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
        const Relief_domain domain{.texel_size = {1.0F, 1.0F}, .across = metal_wrap_mode_code_periodic, .down = metal_wrap_mode_code_periodic};
        const Relief_transport settings{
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
            {{.index = 0U, .buffer = image.uniform(settings)}, {.index = 1U, .buffer = image.uniform(domain)}})};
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

}
