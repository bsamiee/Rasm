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
#include "graphics/imaging/color/channels.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Differences in straight light take the whole gain of target over floored quantile within its limits and premultiply the clipped signal by peak opacity", "[gpu][color]") {
    const auto [scaled, target, quantile, floor, gain] = GENERATE(table<std::uint32_t, float, float, float, float>(
        {{0, 0.75F, 0, 0, 0.75F},
            {1, 0.625F, 0.25F, 0, 2},
            {1, 0.875F, 0.25F, 0, 4},
            {1, 0.125F, 0.5F, 0, 1},
            {1, 1, 0.03125F, 0, 8},
            {1, 0.375F, 0, 0.0625F, 6},
            {1, 0.5F, 0.125F, 0.25F, 2},
            {1, 0.75F, 0, 0, 8}}));
    CAPTURE(scaled, target, quantile, floor, gain);
    const auto alpha = GENERATE(0.25F, 0.5F);
    const std::array shifts{-0.25F, -0.03125F, 0.0F, 0.0625F, 0.25F};
    const Image image{.extent = MTLSizeMake(shifts.size(), 1, 1)};
    const auto source = shifts | std::views::transform([=](float x) { return std::array{alpha * (0.5F + x), alpha * (0.5F - 2 * x), alpha * 0.5F, alpha}; }) | std::ranges::to<std::vector>();
    const auto reference = image.plane(std::vector(shifts.size(), std::array{0.375F, 0.375F, 0.375F, 0.75F}), shifts.size());
    const auto reach = image.plane(std::array{std::array{1.0F, 0.0F, 0.0F, 0.0F}, std::array{quantile, 1.0F, 0.0F, 0.0F}}, 2);
    const Difference_parameters parameters{
        .reference = {reference.gpuResourceID._impl},
        .reach = {reach.gpuResourceID._impl},
        .gain = target,
        .low = 1,
        .high = 8,
        .floor = floor,
        .midpoint = 0.375F,
        .alpha_base = 0.125F,
        .alpha_limit = 0.75F,
        .alpha_slope = 0.5F,
        .scaled = scaled,
        .pad = 0
    };
    const auto actual = image.color_program("difference", parameters, source, {reference, reach});
    std::ranges::for_each(std::views::indices(shifts.size()), [&](std::size_t pixel) {
        const float delta = shifts[pixel] * gain;
        const float opacity = std::min(0.75F, 0.125F + std::abs(delta));
        const float center = opacity * 0.375F;
        const std::array expected{std::clamp(center + delta * opacity, 0.0F, opacity), std::clamp(center - 2 * delta * opacity, 0.0F, opacity), center, opacity};
        CAPTURE(pixel, alpha);
        CHECK_THAT(actual[pixel], Catch::Matchers::RangeEquals(expected, test::Tolerance{1e-6}));
    });
}

}
