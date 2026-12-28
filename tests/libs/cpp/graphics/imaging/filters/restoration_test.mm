#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <functional>
#include <random>
#include <ranges>
#include <utility>
#include <vector>

#include "metal/operation.hpp"

extern "C" {
#include "graphics/imaging/filters/restoration.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Quieting photon noise keeps the mean light of a flat picture", "[gpu][filters]") {
    constexpr std::uint32_t side = 64;
    constexpr Noise_profile noise{.shot = 0.01F, .read = 0.0004F};
    const auto photons = GENERATE(5.0, 30.0);
    CAPTURE(photons);
    std::mt19937 draws{1};
    std::poisson_distribution<int> counted{photons};
    std::normal_distribution<float> electronic{0.0F, std::sqrt(noise.read)};
    @autoreleasepool {
        const test::metal::Operation_stage stage{side, side};
        const auto drawn =
            std::views::repeat(0, 3U * side * side) | std::views::transform([&](int) { return noise.shot * static_cast<float>(counted(draws)) + electronic(draws); }) | std::ranges::to<std::vector>();
        const auto source = stage.plane([&](std::uint32_t x, std::uint32_t y) {
            const auto at = 3U * (y * side + x);
            return std::array{drawn[at], drawn[at + 1U], drawn[at + 2U], 1.0F};
        });
        const imaging_noise settings{.reduction = {.noise = noise, .measured = 0U, .luminance = 2.0F, .chroma = 2.0F}, .measurement = {.share = 0.5F, .clipping = 100.0F}, .levels = 1U};
        const auto actual = stage.picture(imaging_noise_plan, settings, imaging_noise_role_quiet, {{.role = imaging_noise_role_picture, .object = source}});
        const auto mean = [](const auto& values) { return std::ranges::fold_left(values, 0.0, std::plus{}) / static_cast<double>(std::ranges::size(values)); };
        const auto green = actual | std::views::transform([](const auto& pixel) static { return static_cast<double>(pixel[1]); }) | std::ranges::to<std::vector>();
        const auto given = std::views::indices(side * side) | std::views::transform([&](std::uint32_t at) { return static_cast<double>(drawn[3U * at + 1U]); }) | std::ranges::to<std::vector>();
        CHECK_THAT(mean(green), Catch::Matchers::WithinRel(mean(given), 0.01));
    }
}

TEST_CASE("Spots darker and brighter than their surroundings are marked apart, and a step between two areas is not", "[gpu][filters]") {
    constexpr std::uint32_t side = 48;
    @autoreleasepool {
        const test::metal::Operation_stage stage{side, side};
        const auto within = [](std::uint32_t x, std::uint32_t y, std::uint32_t middle) { return x + 1U >= middle && x <= middle + 1U && y + 1U >= 24U && y <= 25U; };
        const auto source = stage.plane([&](std::uint32_t x, std::uint32_t y) {
            const auto level = within(x, y, 10U) ? 0.02F : within(x, y, 38U) ? 6.0F : x < 24U ? 0.25F : 1.0F;
            return std::array{level, level, level, 1.0F};
        });
        const imaging_defects settings{
            .search = {.light = {.rgb = {0.2126F, 0.7152F, 0.0722F}}, .threshold = 0.5F, .softness = 0.25F, .reach = 6.0F, .isolation = 0.0F, .dark = 1.0F, .bright = 1.0F},
            .spots = 3.0F,
            .growth = 0.0F
        };
        const auto marks = stage.picture(imaging_defects_plan, settings, imaging_defects_role_marks, {{.role = imaging_defects_role_picture, .object = source}});
        std::ranges::for_each(std::views::indices(side * side), [&](std::uint32_t at) {
            const auto [x, y] = std::pair{at % side, at / side};
            CAPTURE(x, y);
            CHECK(marks[at] == std::array{within(x, y, 10U) ? 1.0F : 0.0F, within(x, y, 38U) ? 1.0F : 0.0F, 0.0F, within(x, y, 10U) || within(x, y, 38U) ? 1.0F : 0.0F});
        });
    }
}

}
