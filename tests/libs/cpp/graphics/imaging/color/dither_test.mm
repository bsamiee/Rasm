#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cstdint>
#include <functional>
#include <ranges>
#include <tuple>
#include <vector>

#include "metal/operation.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/color/blue_noise.h"
#include "graphics/imaging/color/dither.h"
}

namespace imaging {
namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::uint32_t side = 64U;
constexpr imaging_noise_mask mask{.domain = noise_mask_domain_code_uniform, .frames = 1, .seed = 5, .spread = 1.5F, .persistence = 1.5F};
constexpr std::array floyd_steinberg{0.0F, 0.0F, 7.0F / 16, 3.0F / 16, 5.0F / 16, 1.0F / 16};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto rounded = [](Threshold_code source, std::int32_t offset) static {
    return Quantized{
        .max_code = 1,
        .amount = 1,
        .evenness = 0,
        .kept_hue = 0,
        .curve = {.kind = code_curve_code_power, .exponent = 1, .offset = 0},
        .mixture = 0,
        .dither = {.thresholds = {}, .weights = {}, .offset = offset, .period = 0, .frames = 1, .doublings = 3, .source = source, .cell = 1}
    };
};

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A flat gray rounded to black and white keeps its light, by a screen, a noise mask or passed-on errors", "[gpu][color]") {
    constexpr float level = 0.3125F;
    const auto [source, passes_on, tolerance] =
        GENERATE(table<Threshold_code, bool, double>({{threshold_code_dispersed, false, 1.0 / 64}, {threshold_code_masks, false, 1.0 / 4096}, {threshold_code_white, true, 0.02}}));
    CAPTURE(source, passes_on);
    const imaging_dither dither{
        .rounding = rounded(source, passes_on ? 1 : 0), .weights = floyd_steinberg.data(), .weight_count = passes_on ? floyd_steinberg.size() : 0U, .columns = 3, .mask_side = side, .mask = mask
    };
    @autoreleasepool {
        const test::metal::Operation_stage stage{side, side};
        const auto gray = [](std::uint32_t, std::uint32_t) static { return std::array{level, level, level, 1.0F}; };
        const auto shown = stage.picture(imaging_dither_plan, dither, imaging_dither_role_picture, {{.role = imaging_dither_role_scene, .object = stage.plane(gray)}});
        const auto light = shown | std::views::transform([](const auto& texel) static { return texel[0]; }) | std::ranges::to<std::vector>();
        CHECK(std::ranges::all_of(light, [](float value) static { return value == 0.0F || value == 1.0F; }));
        CHECK_THAT(std::ranges::fold_left(light, 0.0, std::plus{}) / static_cast<double>(light.size()), Catch::Matchers::WithinAbs(double{level}, tolerance));
    }
}

TEST_CASE("A noise mask holds each level once in every channel", "[gpu][color]") {
    constexpr std::uint32_t across = 16U;
    const auto channel = GENERATE(0UZ, 1UZ, 2UZ, 3UZ);
    CAPTURE(channel);
    @autoreleasepool {
        const test::metal::Operation_stage stage{across, across};
        const auto values = stage.picture(imaging_noise_mask_plan, mask, imaging_noise_mask_role_mask);
        auto levels = values | std::views::transform([channel](const auto& texel) { return texel[channel]; }) | std::ranges::to<std::vector>();
        std::ranges::sort(levels);
        const auto expected =
            std::views::indices(across * across) | std::views::transform([](std::uint32_t rank) static { return (static_cast<float>(rank) + 0.5F) / static_cast<float>(across * across); });
        CHECK_THAT(levels, Catch::Matchers::RangeEquals(expected | std::ranges::to<std::vector>(), test::Tolerance{1e-6}));
    }
}

}
}
