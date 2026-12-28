#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <functional>
#include <random>
#include <ranges>
#include <vector>

#include "metal/operation.hpp"

extern "C" {
#include "graphics/imaging/filters/repair.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A hole filled from a darker area takes the light around it and keeps the grain", "[gpu][filters]") {
    constexpr std::uint32_t side = 64;
    constexpr double grain = 0.15;
    constexpr Picture_repair from_the_right{
        .repair =
            {.stage = repair_stage_density,
                .black = 0.0001F,
                .sampling = metal_sampling_code_nearest,
                .donors = 1U,
                .donor = {{.seconds = 1.0F, .offset = {28.0F, 0.0F}, .evidence = repair_evidence_copied}, {}}},
        .search = {.along = {1.0F, 0.0F}, .radius = 1U},
        .rounds = 1U
    };
    const auto in_hole = [](std::uint32_t at) static { return at % side >= 20U && at % side < 32U && at / side >= 20U && at / side < 32U; };
    std::mt19937 draws{1};
    std::normal_distribution<double> clumps{0.0, grain};
    const auto light = std::views::indices(side * side)
                       | std::views::transform([&](std::uint32_t at) { return static_cast<float>(in_hole(at) ? 8.0 : std::exp2((at % side < 38U ? -1.0 : -3.0) + clumps(draws))); })
                       | std::ranges::to<std::vector>();
    @autoreleasepool {
        const test::metal::Operation_stage stage{side, side};
        const auto source = stage.plane([&](std::uint32_t x, std::uint32_t y) {
            const auto level = light[y * side + x];
            return std::array{level, level, level, 1.0F};
        });
        const auto holes = stage.plane([&](std::uint32_t x, std::uint32_t y) { return std::array{0.0F, 0.0F, 0.0F, in_hole(y * side + x) ? 1.0F : 0.0F}; });
        const auto actual = stage.picture(
            imaging_repair_plan, from_the_right, imaging_repair_role_repaired, {{imaging_repair_role_picture, source}, {imaging_repair_role_holes, holes}, {imaging_repair_role_first, source}});
        const auto filled =
            std::views::indices(side * side) | std::views::filter(in_hole) | std::views::transform([&](std::uint32_t at) { return std::log2(double{actual[at][1]}); }) | std::ranges::to<std::vector>();
        const auto count = static_cast<double>(filled.size());
        const auto mean = std::ranges::fold_left(filled, 0.0, std::plus{}) / count;
        const auto variance = std::ranges::fold_left(filled, 0.0, [mean](double sum, double level) { return sum + (level - mean) * (level - mean); }) / count;
        CHECK_THAT(mean, Catch::Matchers::WithinAbs(-1.0, 0.1));
        CHECK_THAT(std::sqrt(variance), Catch::Matchers::WithinRel(grain, 0.25));
    }
}

}
