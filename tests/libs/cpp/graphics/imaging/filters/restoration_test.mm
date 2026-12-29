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
#include <vector>

#include "graphics/imaging/filters/restoration.h"
#include "metal/image.hxx"
#include "metal/operation.hxx"

namespace imaging {

namespace {

using test::metal::Operation_stage;

// --- [FIXTURES] ------------------------------------------------------------------------

auto gray(float light) -> std::array<float, 4> { return {light, light, light, 1.0F}; }

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Quieting photon noise evens a flat picture and keeps its mean light", "[gpu][filters]") {
    struct Moments {
        double mean;
        double deviation;

        static auto of(const std::vector<std::array<float, 4>>& texels) -> Moments {
            const auto count = static_cast<double>(texels.size());
            const auto green = texels | std::views::transform([](const auto& texel) static { return double{texel[1]}; });
            const auto mean = std::ranges::fold_left(green, 0.0, std::plus{}) / count;
            return {.mean = mean, .deviation = std::sqrt(std::ranges::fold_left(green, 0.0, [mean](double sum, double light) { return sum + (light - mean) * (light - mean); }) / count)};
        }
    };

    constexpr std::uint32_t side = 64;
    constexpr imaging_noise_profile noise{.shot = 0.01F, .read = 0.0004F};
    const auto photons = GENERATE(5.0, 30.0);
    CAPTURE(photons);
    std::mt19937 draws{1};
    std::poisson_distribution<int> counted{photons};
    std::normal_distribution<float> electronic{0.0F, std::sqrt(noise.read)};
    const auto lane = [&] { return noise.shot * static_cast<float>(counted(draws)) + electronic(draws); };
    const auto given = std::views::indices(side * side) | std::views::transform([&](std::uint32_t) { return std::array{lane(), lane(), lane(), 1.0F}; }) | std::ranges::to<std::vector>();
    @autoreleasepool {
        const Operation_stage stage{side, side};
        const imaging_noise settings{.reduction = {.noise = noise, .luminance = 2.0F, .chroma = 2.0F}, .measurement = {.share = 0.5F, .clipping = 100.0F}, .levels = 1U};
        const auto quiet = stage.picture(imaging_noise_plan, settings, imaging_noise_role_quiet, {{.role = imaging_noise_role_picture, .object = stage.plane([&](std::uint32_t x, std::uint32_t y) {
                                                                                                       return given[y * side + x];
                                                                                                   })}});
        const auto before = Moments::of(given);
        const auto after = Moments::of(quiet);
        CHECK_THAT(after.mean, Catch::Matchers::WithinRel(before.mean, 0.01));
        CHECK(after.deviation < 0.5 * before.deviation);
    }
}

TEST_CASE("Grain added against banding stays within one step of the output's code, in shadow as in light", "[gpu][filters]") {
    constexpr float exponent = 2.2F;
    const auto light = GENERATE(0.002F, 0.8F);
    const auto step = GENERATE(1.0F / 255.0F, 1.0F / 1023.0F);
    CAPTURE(light, step);
    constexpr NSUInteger side = 32;
    with_image(side, side, [&](const Image& image) {
        const imaging_debanding settings{
            .deband = {.radius = 8.0F, .threshold = 0.02F, .dither = 1.0F, .step = step}, .output = {.law = shading_transfer_law_power, .exponent = {.x = exponent, .y = exponent, .z = exponent}}
        };
        const auto actual = image.pass("imaging_deband_picture", {image.solid(gray(light), side, side)}, {image.uniform(settings)});
        const auto code = [](float level) static { return std::pow(level, 1.0F / exponent); };
        const auto furthest = std::ranges::max(actual | std::views::transform([&](const auto& texel) { return std::abs(code(texel[1]) - code(light)) / step; }));
        CHECK(furthest < 1.01F);
        CHECK(furthest > 0.5F);
    });
}

}
