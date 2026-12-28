#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <limits>
#include <numbers>
#include <ranges>
#include <tuple>
#include <utility>

#include "metal/image.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/color/grading.h"
#include "graphics/shading/color/transfers.h"
}

namespace imaging {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr double pq_peak = 10'000.0;

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto gray = [](double level) static { return std::array{float(level), float(level), float(level), 0.375F}; };

constexpr auto uniform = [](float level) static { return packed_float3{.x = level, .y = level, .z = level}; };

constexpr auto displayed = [](shading_transfer_law law, float white, float peak, float black = 0) static {
    auto curve = shading_transfer{};
    curve.law = law;
    curve.range = {.white = white, .peak = peak};
    curve.black = black;
    curve.luminance = {.x = 0.2627F, .y = 0.6780F, .z = 0.0593F};
    return curve;
};

constexpr auto pq_signal = [](double nits) static {
    const auto powered = std::pow(std::max(nits, 0.0) / pq_peak, 2610.0 / 16384);
    return std::pow((3424 + 2413 * 32 * powered) / (4096 + 2392 * 32 * powered), 2523.0 / 32);
};

constexpr auto hlg_scene = [](double signal) static {
    constexpr double log_gain = 0.17883277;
    const double log_offset = 0.5 - log_gain * std::log(4 * log_gain);
    return signal <= 0.5 ? std::pow(signal / std::numbers::sqrt3, 2.0) : (std::exp((signal - log_offset) / log_gain) + 1 - 4 * log_gain) / 12;
};

auto gray_transfer(const Imaging_transfer& step, const auto& levels, auto sample, test::Tolerance tolerance) -> void {
    const auto transfer = std::apply([&](auto... level) { return std::array{sample(level)...}; }, levels);
    const auto input = std::apply([](const auto&... value) static { return std::array{gray(value.first)...}; }, transfer);
    const auto actual = transform_row("imaging_transfer", step, input);
    std::ranges::for_each(std::views::zip(levels, transfer, actual), [&](const auto& row) {
        const auto& [value, expected, pixel] = row;
        CAPTURE(value);
        CHECK_THAT(pixel, Catch::Matchers::RangeEquals(gray(expected.second), tolerance));
    });
}

}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [PQ]

TEST_CASE("ST 2084 maps absolute luminance to the same PQ signal at every reference white", "[gpu][color]") {
    const auto white = GENERATE(100.0F, 203.0F);
    const auto inverted = GENERATE(0U, 1U);
    constexpr std::array nits{-100.0, 0.0, 0.001, 0.18, 1.0, 100.0, 1000.0, 4000.0, pq_peak};
    const Imaging_transfer settings{.curve = displayed(shading_transfer_law_pq, white, static_cast<float>(pq_peak)), .inverted = inverted};
    CAPTURE(white, inverted);
    const auto sample = [&](double level) {
        const auto signal = inverted != 0 && level < 0 ? -0.1 : pq_signal(level);
        const auto linear = (inverted == 0 ? level : std::max(level, 0.0)) / double(white);
        return inverted == 0 ? std::pair{linear, signal} : std::pair{signal, linear};
    };
    gray_transfer(settings, nits, sample, {.absolute = 1e-9, .relative = 2e-4});
}

TEST_CASE("ST 2084 holds light and signal past its range at the 10000-nit peak", "[gpu][color]") {
    const auto white = GENERATE(100.0F, 203.0F);
    const auto inverted = GENERATE(0U, 1U);
    const std::array beyond{gray(inverted == 0 ? 2 * pq_peak / double(white) : 2.5), gray(std::numeric_limits<double>::infinity())};
    const Imaging_transfer settings{.curve = displayed(shading_transfer_law_pq, white, static_cast<float>(pq_peak)), .inverted = inverted};
    const auto actual = transform_row("imaging_transfer", settings, beyond);
    CAPTURE(white, inverted);
    CHECK_THAT(actual | std::views::join,
        Catch::Matchers::RangeEquals(std::views::repeat(gray(inverted == 0 ? 1.0 : pq_peak / double(white)), beyond.size()) | std::views::join, test::Tolerance{.absolute = 1e-9, .relative = 2e-4}));
}

// --- [HLG]

TEST_CASE("The BT.2100 HLG display gain follows scene luminance with black adjustment in signal space", "[gpu][color]") {
    const auto peak = GENERATE(500.0F, 1000.0F, 2000.0F);
    const auto black = GENERATE(0.0, 0.005);
    const auto inverted = GENERATE(0U, 1U);
    constexpr auto white = 200.0F;
    constexpr std::array signals{std::array{0.4999F, 0.5F, 0.5001F, 1.0F}, std::array{0.75F, 0.25F, 0.875F, 0.25F}, gray(0.0), gray(0.25), gray(1.0)};
    const double gamma = 1.2 + 0.42 * std::log10(double(peak) / 1000.0);
    const double lift = std::sqrt(3.0 * std::pow(black / double(peak), 1.0 / gamma));
    const double span = 1.0 - lift;
    const Imaging_transfer settings{.curve = displayed(shading_transfer_law_hlg, white, peak, static_cast<float>(black)), .inverted = inverted};
    const auto shown = [=, luma = settings.curve.luminance](const std::array<float, 4>& signal) {
        const auto scene = [=](float code) { return hlg_scene(span * double(code) + lift); };
        const double red = scene(signal[0]);
        const double green = scene(signal[1]);
        const double blue = scene(signal[2]);
        const double luminance = double(luma.x) * red + double(luma.y) * green + double(luma.z) * blue;
        const double gain = luminance > 0.0 ? std::pow(luminance, gamma - 1.0) * double(peak) / double(white) : 0.0;
        return std::array{float(red * gain), float(green * gain), float(blue * gain), signal[3]};
    };
    const auto display = std::apply([&](const auto&... signal) { return std::array{shown(signal)...}; }, signals);
    const auto& input = inverted == 0U ? display : signals;
    const auto actual = transform_row("imaging_transfer", settings, input);
    CAPTURE(peak, black, inverted);
    const auto& expected = inverted == 0U ? signals : display;
    CHECK_THAT(actual | std::views::join, Catch::Matchers::RangeEquals(expected | std::views::join, test::Tolerance{.absolute = 2e-6, .relative = 2e-5}));
}

TEST_CASE("HLG decodes negative signal channels to black", "[gpu][color]") {
    constexpr Imaging_transfer settings{.curve = displayed(shading_transfer_law_hlg, 200, 1000), .inverted = 1};
    const auto actual = transform_row("imaging_transfer", settings, std::views::single(std::array{-0.25F, 0.5F, 0.5F, 1.0F})).front();
    const double scene = hlg_scene(0.5);
    const double level = scene * std::pow((0.6780 + 0.0593) * scene, 0.2) * 1000 / 200;
    CHECK_THAT(actual, Catch::Matchers::RangeEquals(std::array{0.0, level, level, 1.0}, test::Tolerance{.absolute = 2e-6, .relative = 2e-5}));
}

// --- [ACES]

TEST_CASE("ACEScc joins the linear toe to the exposure scale and caps decoded light at half precision", "[gpu][color]") {
    const auto inverted = GENERATE(0U, 1U);
    constexpr double toe = 0x1p-16;
    constexpr std::array light{-1.0, 0.0, toe / 2, toe, 1.99 * toe, 2 * toe, 2.01 * toe, 0.18, 1.0, 65504.0, 131072.0};
    const auto code = [=](double value) {
        const auto adjusted = std::max(toe, value < 2 * toe ? toe + value / 2 : value);
        return (std::log2(adjusted) + 9.72) / 17.52;
    };
    CAPTURE(inverted);
    const auto sample = [&](double value) {
        const auto signal = code(value);
        return inverted == 0 ? std::pair{value, signal} : std::pair{signal, std::clamp(value, 0.0, 65504.0)};
    };
    gray_transfer({.curve = shading_transfer_acescc, .inverted = inverted}, light, sample, {.absolute = 1e-7, .relative = 2e-5});
}

TEST_CASE("An absent ACEScc channel stays absent without poisoning the other channels", "[gpu][color]") {
    const auto inverted = GENERATE(0U, 1U);
    const std::array signal{0.5F, std::numeric_limits<float>::quiet_NaN(), 0.25F, 1.0F};
    const auto actual = transform_row("imaging_transfer", Imaging_transfer{.curve = shading_transfer_acescc, .inverted = inverted}, std::views::single(signal)).front();
    const auto expected = inverted == 0 ? std::array{(std::log2(0.5) + 9.72) / 17.52, (std::log2(0.25) + 9.72) / 17.52} : std::array{std::exp2(0.5 * 17.52 - 9.72), std::exp2(0.25 * 17.52 - 9.72)};
    CAPTURE(inverted);
    CHECK(std::isnan(actual[1]));
    CHECK_THAT((std::array{actual[0], actual[2]}), Catch::Matchers::RangeEquals(expected, test::Tolerance{.absolute = 1e-7, .relative = 2e-5}));
}

// --- [CAMERA_LOG]

TEST_CASE("Camera log joins the linear segment at the declared slope and exposure", "[gpu][color]") {
    const auto inverted = GENERATE(0U, 1U);
    constexpr std::array lights{-0.5, 0.0, 0.4999, 0.5, 0.5001, 1.5};
    const auto signal = [](double x) { return x <= 0.5 ? 0.375 + 0.75 * x : 0.75 + 0.5 * std::log2(x + 0.5); };
    auto curve = shading_transfer{};
    curve.law = shading_transfer_law_logarithmic;
    curve.logarithm = {
        .log2_slope = uniform(0.5F),
        .log_side_offset = uniform(0.25F),
        .linear_side_slope = uniform(2.0F),
        .linear_side_offset = uniform(1.0F),
        .has_camera = 1,
        .linear_side_break = uniform(0.5F),
        .linear_slope = uniform(0.75F)
    };
    CAPTURE(inverted);
    const auto sample = [&](double value) { return inverted == 0 ? std::pair{value, signal(value)} : std::pair{signal(value), value}; };
    gray_transfer({.curve = curve, .inverted = inverted}, lights, sample, {.absolute = 2e-6, .relative = 2e-5});
}

// --- [POWER_CURVES]

TEST_CASE("The quadratic exponent extends negative light by clamping, reflection or pass through and joins its tangent toe", "[gpu][color]") {
    const auto [mirror, pass] = GENERATE(table<bool, bool>({{false, false}, {true, false}, {false, true}}));
    const auto toe = GENERATE(0U, 1U);
    const auto forward = GENERATE(0U, 1U);
    auto curve = shading_transfer{};
    curve.law = shading_transfer_law_power;
    curve.below = mirror ? shading_transfer_below_mirrored : pass ? shading_transfer_below_kept : shading_transfer_below_continued;
    curve.exponent = uniform(2.0F);
    curve.offset = uniform(toe != 0 ? 0.25F : 0.0F);
    constexpr std::array lights{-0.75, -0.125, 0.0, 0.125, 0.2499, 0.25, 0.2501, 0.75};
    const auto signal = [&](double x) {
        const double t = std::abs(x);
        const double raised = toe != 0 ? 0.64 * (t + std::pow(std::max(0.0, t - 0.25), 2)) : t * t;
        return x >= 0 ? raised : mirror ? -raised : pass ? x : toe != 0 ? 0.64 * x : 0.0;
    };
    CAPTURE(mirror, pass, toe, forward);
    const auto sample = [&](double value) {
        const auto encoded = signal(value);
        const auto decoded = mirror || pass || toe != 0 ? value : std::max(value, 0.0);
        return forward != 0 ? std::pair{value, encoded} : std::pair{encoded, decoded};
    };
    gray_transfer({.curve = curve, .inverted = forward}, lights, sample, {.absolute = 2e-6, .relative = 2e-5});
}

}
