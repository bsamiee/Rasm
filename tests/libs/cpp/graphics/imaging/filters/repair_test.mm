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

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr std::uint32_t side = 64;
constexpr std::uint32_t first = 20;
constexpr std::uint32_t last = 32;
constexpr float shift = 28.0F;

constexpr Picture_repair from_the_right{
    .repair =
        {.stage = repair_stage_density,
            .black = 0.0001F,
            .sampling = metal_sampling_code_nearest,
            .donors = 1,
            .donor = {{.motion = {}, .seconds = 1, .offset = {shift, 0}, .evidence = repair_evidence_copied}, {}}},
    .search = {.along = {1, 0}, .aside = 0, .reach = 0, .radius = 1, .faith = 0, .spread = 0, .seed = 0},
    .searches = 0,
    .widest = 0,
    .rounds = 1
};

constexpr auto in_hole(std::uint32_t x, std::uint32_t y) -> bool { return x >= first && x < last && y >= first && y < last; }

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A hole filled from a darker area takes the light around it and keeps the grain", "[gpu][filters]") {
    constexpr float grain = 0.15F;
    std::mt19937 draws{1};
    std::normal_distribution<float> clumps{0.0F, grain};
    @autoreleasepool {
        const test::metal::Operation_stage stage{side, side};
        const auto stops = [&](std::uint32_t x) { return (x < 38U ? -1.0F : -3.0F) + clumps(draws); };
        const auto light = std::views::indices(side * side)
                           | std::views::transform([&](std::uint32_t at) { return in_hole(at % side, at / side) ? 8.0F : std::exp2(stops(at % side)); })
                           | std::ranges::to<std::vector>();
        const auto source = stage.plane([&](std::uint32_t x, std::uint32_t y) {
            const auto level = light[y * side + x];
            return std::array{level, level, level, 1.0F};
        });
        const auto holes = stage.plane([](std::uint32_t x, std::uint32_t y) static { return std::array{0.0F, 0.0F, 0.0F, in_hole(x, y) ? 1.0F : 0.0F}; });
        const auto actual = stage.picture(imaging_repair_plan,
            from_the_right,
            imaging_repair_role_repaired,
            {{.role = imaging_repair_role_picture, .object = source}, {.role = imaging_repair_role_holes, .object = holes}, {.role = imaging_repair_role_first, .object = source}});
        const auto filled = std::views::indices(side * side) | std::views::filter([](std::uint32_t at) static { return in_hole(at % side, at / side); }) | std::views::transform([&](std::uint32_t at) {
            return static_cast<double>(std::log2(actual[at][1]));
        }) | std::ranges::to<std::vector>();
        const auto mean = std::ranges::fold_left(filled, 0.0, std::plus{}) / static_cast<double>(filled.size());
        const auto spread = std::sqrt(std::ranges::fold_left(filled, 0.0, [&](double sum, double level) { return sum + ((level - mean) * (level - mean)); }) / static_cast<double>(filled.size()));
        CHECK_THAT(mean, Catch::Matchers::WithinAbs(-1.0, 0.1));
        CHECK_THAT(spread, Catch::Matchers::WithinRel(static_cast<double>(grain), 0.25));
    }
}

}
