#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <limits>
#include <numbers>
#include <ranges>
#include <span>
#include <vector>

#include "../image.hpp"
#include "catch2/tolerance.hpp"

extern "C" {
#include "graphics/imaging/color/transfers.h"
}

namespace imaging {

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto gray = [](double level) static { return std::array{float(level), float(level), float(level), 0.375F}; };

constexpr auto uniform = [](float level) static { return packed_float3{.x = level, .y = level, .z = level}; };

constexpr auto hlg_scene = [](double signal) static {
    constexpr double log_gain = 0.17883277;
    const double log_offset = 0.5 - log_gain * std::log(4 * log_gain);
    return signal <= 0.5 ? std::pow(signal / std::numbers::sqrt3, 2.0) : (std::exp((signal - log_offset) / log_gain) + 1 - 4 * log_gain) / 12;
};

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("ST 2084 maps absolute luminance to the same PQ signal at every reference white", "[gpu][color]") {
    const auto white = GENERATE(100.0F, 203.0F);
    const auto inverted = GENERATE(0U, 1U);
    constexpr std::array nits{-100.0, 0.0, 0.001, 0.18, 1.0, 100.0, 1000.0, 4000.0, 10000.0};
    const auto signal = [](double level) {
        const double powered = std::pow(std::max(level, 0.0) / 10000, 2610.0 / 16384);
        return std::pow((3424 + 2413 * 32 * powered) / (4096 + 2392 * 32 * powered), 2523.0 / 32);
    };
    const Image image{.extent = MTLSizeMake(nits.size(), 1, 1)};
    const Transfer_pq_parameters settings{.transfer = {.inverted = inverted}, .range = {.white = white, .peak = 10000}};
    const auto input = nits | std::views::transform([&](double level) { return gray(inverted == 0 ? level / double(white) : level < 0 ? -0.1 : signal(level)); }) | std::ranges::to<std::vector>();
    const auto result = image.color_program("transfer_pq", settings, input);
    std::ranges::for_each(std::views::zip(nits, result), [&](const auto& sample) {
        const auto [level, actual] = sample;
        CAPTURE(white, inverted, level);
        const auto expected = inverted == 0 ? signal(level) : std::max(level, 0.0) / double(white);
        CHECK_THAT(actual, Catch::Matchers::RangeEquals(gray(expected), test::Tolerance{1e-9, 2e-4}));
    });
}

TEST_CASE("ST 2084 holds light and signal past its range at the 10000-nit peak", "[gpu][color]") {
    const auto white = GENERATE(100.0F, 203.0F);
    const auto inverted = GENERATE(0U, 1U);
    const std::array beyond{inverted == 0 ? 20000.0 / double(white) : 2.5, std::numeric_limits<double>::infinity()};
    const Image image{.extent = MTLSizeMake(beyond.size(), 1, 1)};
    const Transfer_pq_parameters settings{.transfer = {.inverted = inverted}, .range = {.white = white, .peak = 10000}};
    const auto actual = image.color_program("transfer_pq", settings, beyond | std::views::transform(gray) | std::ranges::to<std::vector>());
    CAPTURE(white, inverted);
    CHECK_THAT(actual | std::views::join,
        Catch::Matchers::RangeEquals(std::views::repeat(gray(inverted == 0 ? 1.0 : 10000.0 / double(white)), beyond.size()) | std::views::join, test::Tolerance{1e-9, 2e-4}));
}

TEST_CASE("The BT.2100 HLG display gain follows scene luminance on both sides of the join", "[gpu][color]") {
    const auto peak = GENERATE(500.0F, 1000.0F, 2000.0F);
    const auto inverted = GENERATE(0U, 1U);
    constexpr std::array signals{std::array{0.4999F, 0.5F, 0.5001F, 1.0F}, std::array{0.75F, 0.25F, 0.875F, 0.25F}, gray(0.25)};
    const Image image{.extent = MTLSizeMake(signals.size(), 1, 1)};
    const Transfer_hlg_parameters settings{.transfer = {.inverted = inverted}, .range = {.white = 200, .peak = peak}, .luminance = {.x = 0.2627F, .y = 0.6780F, .z = 0.0593F}};
    const auto display = signals | std::views::transform([&](const auto& signal) {
        const auto red = hlg_scene(double(signal[0]));
        const auto green = hlg_scene(double(signal[1]));
        const auto blue = hlg_scene(double(signal[2]));
        const double luma = 0.2627 * red + 0.6780 * green + 0.0593 * blue;
        const double gamma = 1.2 + 0.42 * std::log10(double(peak) / 1000);
        const double gain = std::pow(luma, gamma) * double(peak) / (luma * 200);
        return std::array{float(red * gain), float(green * gain), float(blue * gain), signal[3]};
    }) | std::ranges::to<std::vector>();
    const auto actual = image.color_program("transfer_hlg", settings, inverted == 0 ? std::span{display} : std::span{signals}.subspan(0));
    CAPTURE(peak, inverted);
    const auto expected = inverted == 0 ? std::span{signals}.subspan(0) : std::span{display};
    CHECK_THAT(actual | std::views::join, Catch::Matchers::RangeEquals(expected | std::views::join, test::Tolerance{2e-6, 2e-5}));
}

TEST_CASE("HLG signals below zero decode to black as negative light encodes to zero", "[gpu][color]") {
    const Image image{.extent = MTLSizeMake(1, 1, 1)};
    const Transfer_hlg_parameters settings{.transfer = {.inverted = 1}, .range = {.white = 200, .peak = 1000}, .luminance = {.x = 0.2627F, .y = 0.6780F, .z = 0.0593F}};
    const auto actual = image.color_program("transfer_hlg", settings, std::views::single(std::array{-0.25F, 0.5F, 0.5F, 1.0F})).front();
    const double scene = hlg_scene(0.5);
    const double level = scene * std::pow((0.6780 + 0.0593) * scene, 0.2) * 1000 / 200;
    CHECK_THAT(actual, Catch::Matchers::RangeEquals(std::array{0.0, level, level, 1.0}, test::Tolerance{2e-6, 2e-5}));
}

TEST_CASE("ACEScc joins the linear toe to the exposure scale and caps decoded light at half precision", "[gpu][color]") {
    const auto inverted = GENERATE(0U, 1U);
    constexpr double toe = 0x1p-16;
    constexpr std::array light{-1.0, 0.0, toe / 2, toe, 1.99 * toe, 2 * toe, 2.01 * toe, 0.18, 1.0, 65504.0, 131072.0};
    const auto code = [=](double value) {
        const auto adjusted = std::max(toe, value < 2 * toe ? toe + value / 2 : value);
        return (std::log2(adjusted) + 9.72) / 17.52;
    };
    const auto input = light | std::views::transform([&](double x) { return gray(inverted == 0 ? x : code(x)); }) | std::ranges::to<std::vector>();
    const Image image{.extent = MTLSizeMake(light.size(), 1, 1)};
    const auto actual = image.color_program("transfer_aces_cc", Transfer_parameters{.inverted = inverted}, input);
    std::ranges::for_each(std::views::zip(light, actual), [&](const auto& row) {
        const auto [value, pixel] = row;
        CAPTURE(value, inverted);
        CHECK_THAT(pixel, Catch::Matchers::RangeEquals(gray(inverted == 0 ? code(value) : std::clamp(value, 0.0, 65504.0)), test::Tolerance{1e-7, 2e-5}));
    });
}

TEST_CASE("An absent ACEScc channel stays absent without poisoning the other channels", "[gpu][color]") {
    const auto inverted = GENERATE(0U, 1U);
    const Image image{.extent = MTLSizeMake(1, 1, 1)};
    const std::array signal{0.5F, std::numeric_limits<float>::quiet_NaN(), 0.25F, 1.0F};
    const auto actual = image.color_program("transfer_aces_cc", Transfer_parameters{.inverted = inverted}, std::views::single(signal)).front();
    const auto expected = inverted == 0 ? std::array{(std::log2(0.5) + 9.72) / 17.52, (std::log2(0.25) + 9.72) / 17.52} : std::array{std::exp2(0.5 * 17.52 - 9.72), std::exp2(0.25 * 17.52 - 9.72)};
    CAPTURE(inverted);
    CHECK(std::isnan(actual[1]));
    CHECK_THAT((std::array{actual[0], actual[2]}), Catch::Matchers::RangeEquals(expected, test::Tolerance{1e-7, 2e-5}));
}

TEST_CASE("Camera log joins the linear segment at the declared slope and exposure", "[gpu][color]") {
    const auto inverted = GENERATE(0U, 1U);
    constexpr std::array lights{-0.5, 0.0, 0.4999, 0.5, 0.5001, 1.5};
    const auto signal = [](double x) { return x <= 0.5 ? 0.375 + 0.75 * x : 0.75 + 0.5 * std::log2(x + 0.5); };
    const Log_parameters settings{
        .curve =
            {.log2_slope = uniform(0.5F),
                .log_side_offset = uniform(0.25F),
                .lin_side_slope = uniform(2.0F),
                .lin_side_offset = uniform(1.0F),
                .has_camera = 1,
                .lin_side_break = uniform(0.5F),
                .linear_slope = uniform(0.75F)},
        .inverted = inverted
    };
    const Image image{.extent = MTLSizeMake(lights.size(), 1, 1)};
    const auto input = lights | std::views::transform([&](double x) { return gray(inverted == 0 ? x : signal(x)); }) | std::ranges::to<std::vector>();
    const auto actual = image.color_program("log", settings, input);
    std::ranges::for_each(std::views::zip(lights, actual), [&](const auto& row) {
        const auto [light, pixel] = row;
        CAPTURE(light, inverted);
        CHECK_THAT(pixel, Catch::Matchers::RangeEquals(gray(inverted == 0 ? signal(light) : light), test::Tolerance{2e-6, 2e-5}));
    });
}

TEST_CASE("The quadratic exponent extends negative light by clamping, reflection or pass through and joins its tangent toe", "[gpu][color]") {
    const auto [mirror, pass] = GENERATE(table<std::uint32_t, std::uint32_t>({{0, 0}, {1, 0}, {0, 1}}));
    const auto toe = GENERATE(0U, 1U);
    const auto forward = GENERATE(0U, 1U);
    const Exponent_parameters settings{.mon_curve = toe, .mirror = mirror, .pass_thru = pass, .forward = forward, .power = uniform(2.0F), .offset = uniform(0.25F)};
    constexpr std::array lights{-0.75, -0.125, 0.0, 0.125, 0.2499, 0.25, 0.2501, 0.75};
    const auto signal = [&](double x) {
        const double t = std::abs(x);
        const double raised = toe != 0 ? 0.64 * (t + std::pow(std::max(0.0, t - 0.25), 2)) : t * t;
        return x >= 0 ? raised : mirror != 0 ? -raised : pass != 0 ? x : toe != 0 ? 0.64 * x : 0.0;
    };
    const Image image{.extent = MTLSizeMake(lights.size(), 1, 1)};
    const auto input = lights | std::views::transform([&](double x) { return gray(forward != 0 ? x : signal(x)); }) | std::ranges::to<std::vector>();
    const auto actual = image.color_program("exponent", settings, input);
    std::ranges::for_each(std::views::zip(lights, actual), [&](const auto& row) {
        const auto [value, pixel] = row;
        CAPTURE(mirror, pass, toe, forward, value);
        const auto expected = forward != 0 ? signal(value) : mirror || pass || toe ? value : std::max(value, 0.0);
        CHECK_THAT(pixel, Catch::Matchers::RangeEquals(gray(expected), test::Tolerance{2e-6, 2e-5}));
    });
}

}
