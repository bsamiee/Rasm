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

#include "metal/image.hpp"
#include "metal/operation.hpp"

extern "C" {
#include "graphics/imaging/filters/restoration.h"
}

namespace imaging {

namespace {

using test::metal::Operation_stage;

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr Light_weights light_shares{.rgb = {.x = 0.2126F, .y = 0.7152F, .z = 0.0722F}};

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
    constexpr Noise_profile noise{.shot = 0.01F, .read = 0.0004F};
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
        const auto quiet =
            stage.picture(imaging_noise_plan, settings, imaging_noise_role_quiet, {{imaging_noise_role_picture, stage.plane([&](std::uint32_t x, std::uint32_t y) { return given[y * side + x]; })}});
        const auto before = Moments::of(given);
        const auto after = Moments::of(quiet);
        CHECK_THAT(after.mean, Catch::Matchers::WithinRel(before.mean, 0.01));
        CHECK(after.deviation < 0.5 * before.deviation);
    }
}

TEST_CASE("Spots darker and brighter than their surroundings are marked apart, and a step between two areas is not", "[gpu][filters]") {
    constexpr std::uint32_t side = 48;
    const auto within = [](std::uint32_t x, std::uint32_t y, std::uint32_t middle) static { return x + 1U >= middle && x <= middle + 1U && y >= 23U && y <= 25U; };
    @autoreleasepool {
        const Operation_stage stage{side, side};
        const auto source = stage.plane([&](std::uint32_t x, std::uint32_t y) { return gray(within(x, y, 10U) ? 0.02F : within(x, y, 38U) ? 6.0F : x < 24U ? 0.25F : 1.0F); });
        const imaging_defects settings{.search = {.light = light_shares, .threshold = 0.5F, .softness = 0.25F, .reach = 6.0F, .dark = 1.0F, .bright = 1.0F}, .spots = 3.0F};
        const auto marks = stage.picture(imaging_defects_plan, settings, imaging_defects_role_marks, {{imaging_defects_role_picture, source}});
        std::ranges::for_each(std::views::indices(side * side), [&](std::uint32_t at) {
            CAPTURE(at % side, at / side);
            const float dark = within(at % side, at / side, 10U) ? 1.0F : 0.0F;
            const float bright = within(at % side, at / side, 38U) ? 1.0F : 0.0F;
            CHECK(marks[at] == std::array{dark, bright, 0.0F, dark + bright});
        });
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
            .deband = {.radius = 8.0F, .threshold = 0.02F, .dither = 1.0F, .step = step}, .output = {.law = shading_transfer_law_power, .exponent = {exponent, exponent, exponent}}
        };
        const auto actual = image.pass("imaging_deband", {image.solid(gray(light), side, side)}, {image.uniform(settings)});
        const auto code = [](float level) static { return std::pow(level, 1.0F / exponent); };
        const auto furthest = std::ranges::max(actual | std::views::transform([&](const auto& texel) { return std::abs(code(texel[1]) - code(light)) / step; }));
        CHECK(furthest < 1.01F);
        CHECK(furthest > 0.5F);
    });
}

TEST_CASE("A stair of pixels is blended to the share the straight edge through it covers, and a kept place stays as it is", "[gpu][filters]") {
    constexpr std::uint32_t width = 48U;
    constexpr std::uint32_t height = 16U;
    const auto kept = GENERATE(0.0F, 1.0F);
    const auto tread = GENERATE(4U, 8U);
    CAPTURE(kept, tread);
    @autoreleasepool {
        const Operation_stage stage{width, height};
        const auto lit = [tread](std::uint32_t x, std::uint32_t y) { return y + x / tread >= 14U ? 1.0F : 0.0F; };
        const Antialias edges{.light = light_shares, .threshold = 0.05F, .search = 12U};
        const auto actual = stage.picture(imaging_antialiasing_plan,
            edges,
            imaging_antialiasing_role_smooth,
            {{imaging_antialiasing_role_picture, stage.plane([&](std::uint32_t x, std::uint32_t y) { return gray(lit(x, y)); })},
                {imaging_antialiasing_role_kept, stage.plane({1U, 1U}, [&](std::uint32_t, std::uint32_t) { return gray(kept); })}});
        const auto covered = [&](std::uint32_t x, std::uint32_t y) { return std::clamp(y - 13.5 + (x + 0.5) / tread, 0.0, 1.0); };
        auto whole = std::views::indices(width * height) | std::views::filter([&](std::uint32_t at) { return at % width >= tread && at % width < width - tread; });
        std::ranges::for_each(whole, [&](std::uint32_t at) {
            const auto x = at % width;
            const auto y = at / width;
            CAPTURE(x, y);
            CHECK_THAT(double{actual[at][0]}, Catch::Matchers::WithinAbs(kept < 1.0F ? covered(x, y) : double{lit(x, y)}, 1e-4));
        });
    }
}

}
