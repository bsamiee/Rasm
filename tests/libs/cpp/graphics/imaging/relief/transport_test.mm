#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <functional>
#include <numbers>
#include <ranges>
#include <span>

#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include "graphics/imaging/relief/heights.h"
#include "metal/operation.hxx"
#include "testing/tolerance.hxx"

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Water follows the relief and the lean of the wall, half as far where they are as steep as stated", "[gpu][relief]") {
    constexpr auto side = 8U;
    test::metal::with_stage(side, side, [](const test::metal::Operation_stage& stage) static {
        constexpr std::array pull{-0.25, 1.25};
        const double steepness = std::hypot(pull[0], pull[1]);
        const imaging_relief relief{
            .domain = {.texel_size = {0.5F, 0.25F}, .across = shading_texture_wrap_clamp, .down = shading_texture_wrap_clamp},
            .downslope = {.drift = {0.25F, 1.0F}, .steepness = static_cast<float>(steepness)}
        };
        const auto rising = stage.plane([](std::uint32_t x, std::uint32_t y) static { return std::array{0.25F * static_cast<float>(x) - 0.0625F * static_cast<float>(y), 0.0F, 0.0F, 1.0F}; });
        const auto flow = stage.picture(imaging_relief_plan, relief, imaging_relief_role_flow, {{.role = imaging_relief_role_heights, .object = rising}})[(side * side + side) / 2U];
        CHECK_THAT(std::span{flow}.first(2U), Catch::Matchers::RangeEquals(std::array{0.5 * pull[0] / steepness, 0.5 * pull[1] / steepness}, test::Tolerance{1e-5}));
    });
}

TEST_CASE("Flow carries a load over the seam, along or across itself, and fades it by the meters it moved", "[gpu][relief]") {
    constexpr auto side = 24U;
    constexpr auto line = 20U;
    constexpr auto reach = 10U;
    constexpr double decay = 4.0;
    const auto carried = GENERATE(imaging_transport_average, imaging_transport_highest, imaging_transport_lowest);
    const bool turned = GENERATE(false, true);
    const float eighth_turn = turned ? std::numbers::pi_v<float> / 4.0F : 0.0F;
    const float mark = carried == imaging_transport_lowest ? -1.0F : 1.0F;
    test::metal::with_stage(side, side, [&](const test::metal::Operation_stage& stage) {
        const imaging_relief relief{
            .domain = {.texel_size = {1.0F, 1.0F}, .across = shading_texture_wrap_periodic, .down = shading_texture_wrap_periodic},
            .transport = {.angle = eighth_turn, .distance = 4.0F * float{reach}, .decay = float{decay}, .steps = reach, .channel = 1U, .carried = carried}
        };
        const auto moved = stage.picture(imaging_relief_plan,
            relief,
            imaging_relief_role_carried,
            {{.role = imaging_relief_role_planes, .object = stage.plane([&](std::uint32_t, std::uint32_t y) { return std::array{7.0F, y == line ? mark : 0.0F, 0.0F, 1.0F}; })},
                {.role = imaging_relief_role_flow, .object = stage.solid({0.0F, 0.5F, 0.0F, 1.0F})},
                {.role = imaging_relief_role_controls, .object = stage.solid({eighth_turn, 0.5F, 0.0F, 1.0F})}});
        const auto weight = [](std::uint32_t below) static { return std::exp(-(below / decay)); };
        const auto mass = carried == imaging_transport_average && !turned ? std::ranges::fold_left(std::views::indices(reach + 1U) | std::views::transform(weight), 0.0, std::plus{}) : 1.0;
        stage.each_pixel(moved, [&](std::uint32_t x, std::uint32_t y, const std::array<float, 4>& pixel) {
            const auto below = (y + side - line) % side;
            CAPTURE(x, y, turned, static_cast<int>(carried));
            CHECK_THAT(pixel[1], Catch::Matchers::WithinAbs(below <= (turned ? 0U : reach) ? double{mark} * weight(below) / mass : 0.0, 2e-3));
            CHECK_THAT(pixel[0], Catch::Matchers::WithinAbs(7.0, 1e-4));
        });
    });
}

}
