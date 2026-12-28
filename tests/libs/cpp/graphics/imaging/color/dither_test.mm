#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <ranges>
#include <vector>

#include "metal/operation.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/color/dither.h"
}

namespace imaging {
namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr imaging_noise_mask mask{.domain = noise_mask_domain_code_uniform, .frames = 1, .seed = 5, .spread = 1.5F, .persistence = 1.5F};

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A flat gray rounded to black and white keeps its light, by a screen, a noise mask or passed-on errors", "[gpu][color]") {
    constexpr std::uint32_t side = 64;
    constexpr float level = 0.3125F;
    constexpr std::array floyd_steinberg{0.0F, 0.0F, 7.0F / 16, 3.0F / 16, 5.0F / 16, 1.0F / 16};
    const auto [source, passed, tolerance] =
        GENERATE(table<Threshold_code, std::size_t, double>({{threshold_code_dispersed, 0, 1.0 / 64}, {threshold_code_masks, 0, 1.0 / 4096}, {threshold_code_white, 6, 0.02}}));
    CAPTURE(source, passed);
    const imaging_dither dither{
        .rounding = {.max_code = 1, .amount = 1, .dither = {.offset = 1, .frames = 1, .doublings = 3, .source = source, .cell = 1}},
        .weights = floyd_steinberg.data(),
        .weight_count = passed,
        .columns = 3,
        .mask_side = side,
        .mask = mask
    };
    @autoreleasepool {
        const test::metal::Operation_stage stage{side, side};
        const auto gray = stage.plane([](std::uint32_t, std::uint32_t) static { return std::array{level, level, level, 1.0F}; });
        const auto shown = stage.picture(imaging_dither_plan, dither, imaging_dither_role_picture, {{.role = imaging_dither_role_scene, .object = gray}});
        const auto light = shown | std::views::transform([](const auto& texel) static { return texel[0]; }) | std::ranges::to<std::vector>();
        CHECK(std::ranges::all_of(light, [](float value) static { return value == 0.0F || value == 1.0F; }));
        CHECK_THAT(std::ranges::fold_left(light, 0.0, std::plus{}) / static_cast<double>(light.size()), Catch::Matchers::WithinAbs(double{level}, tolerance));
    }
}

TEST_CASE("A noise mask holds each level once in every channel, and its neighbors lie further apart than those of white noise", "[gpu][color]") {
    constexpr std::uint32_t side = 16;
    constexpr double white_noise = 1.0 / 3;
    const auto channel = GENERATE(0UZ, 1UZ, 2UZ, 3UZ);
    CAPTURE(channel);
    @autoreleasepool {
        const test::metal::Operation_stage stage{side, side};
        const auto values = stage.picture(imaging_noise_mask_plan, mask, imaging_noise_mask_role_mask);
        const auto level = [&](std::size_t at) { return values[at][channel]; };
        const auto apart = [&](double sum, std::size_t at) { return sum + std::abs(double(level(at)) - double(level(at / side * side + (at + 1) % side))); };
        CHECK(std::ranges::fold_left(std::views::indices(values.size()), 0.0, apart) / static_cast<double>(values.size()) > 1.3 * white_noise);
        auto levels = std::views::indices(values.size()) | std::views::transform(level) | std::ranges::to<std::vector>();
        std::ranges::sort(levels);
        const auto expected = std::views::indices(values.size()) | std::views::transform([](std::size_t rank) static { return (static_cast<float>(rank) + 0.5F) / (side * side); });
        CHECK_THAT(levels, Catch::Matchers::RangeEquals(expected | std::ranges::to<std::vector>(), test::Tolerance{1e-6}));
    }
}

}
