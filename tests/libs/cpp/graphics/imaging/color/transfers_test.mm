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
#include <string>
#include <tuple>
#include <utility>
#include <vector>

#include "catch2/tolerance.hpp"
#include "metal/image.hpp"

extern "C" {
#include "graphics/imaging/color/luts.h"
#include "graphics/imaging/color/transfers.h"
}

namespace imaging {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr double pq_peak = 10'000.0;

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto gray = [](double level) static { return std::array{float(level), float(level), float(level), 0.375F}; };

constexpr auto uniform = [](float level) static { return packed_float3{.x = level, .y = level, .z = level}; };

constexpr auto pq_signal = [](double nits) static {
    const auto powered = std::pow(std::max(nits, 0.0) / pq_peak, 2610.0 / 16384);
    return std::pow((3424 + 2413 * 32 * powered) / (4096 + 2392 * 32 * powered), 2523.0 / 32);
};

constexpr auto hlg_scene = [](double signal) static {
    constexpr double log_gain = 0.17883277;
    const double log_offset = 0.5 - log_gain * std::log(4 * log_gain);
    return signal <= 0.5 ? std::pow(signal / std::numbers::sqrt3, 2.0) : (std::exp((signal - log_offset) / log_gain) + 1 - 4 * log_gain) / 12;
};

auto gray_transfer(std::string function, const auto& parameters, const auto& levels, auto sample, test::Tolerance tolerance) -> void {
    const auto transfer = std::apply([&](auto... level) { return std::array{sample(level)...}; }, levels);
    const auto input = std::apply([](const auto&... value) static { return std::array{gray(value.first)...}; }, transfer);
    const auto actual = transform_row(std::move(function), parameters, input);
    std::ranges::for_each(std::views::zip(levels, transfer, actual), [&](const auto& row) {
        const auto& [value, expected, pixel] = row;
        CAPTURE(value);
        CHECK_THAT(pixel, Catch::Matchers::RangeEquals(gray(expected.second), tolerance));
    });
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("ST 2084 maps absolute luminance to the same PQ signal at every reference white", "[gpu][color]") {
    const auto white = GENERATE(100.0F, 203.0F);
    const auto inverted = GENERATE(0U, 1U);
    constexpr std::array nits{-100.0, 0.0, 0.001, 0.18, 1.0, 100.0, 1000.0, 4000.0, pq_peak};
    const Transfer_pq_parameters settings{.transfer = {.inverted = inverted}, .range = {.white = white, .peak = static_cast<float>(pq_peak)}};
    CAPTURE(white, inverted);
    const auto sample = [&](double level) {
        const auto signal = inverted != 0 && level < 0 ? -0.1 : pq_signal(level);
        const auto linear = (inverted == 0 ? level : std::max(level, 0.0)) / double(white);
        return inverted == 0 ? std::pair{linear, signal} : std::pair{signal, linear};
    };
    gray_transfer("transfer_pq", settings, nits, sample, {.absolute = 1e-9, .relative = 2e-4});
}

TEST_CASE("ST 2084 holds light and signal past its range at the 10000-nit peak", "[gpu][color]") {
    const auto white = GENERATE(100.0F, 203.0F);
    const auto inverted = GENERATE(0U, 1U);
    const std::array beyond{gray(inverted == 0 ? 2 * pq_peak / double(white) : 2.5), gray(std::numeric_limits<double>::infinity())};
    const Transfer_pq_parameters settings{.transfer = {.inverted = inverted}, .range = {.white = white, .peak = static_cast<float>(pq_peak)}};
    const auto actual = transform_row("transfer_pq", settings, beyond);
    CAPTURE(white, inverted);
    CHECK_THAT(actual | std::views::join,
        Catch::Matchers::RangeEquals(std::views::repeat(gray(inverted == 0 ? 1.0 : pq_peak / double(white)), beyond.size()) | std::views::join, test::Tolerance{.absolute = 1e-9, .relative = 2e-4}));
}

TEST_CASE("The BT.2100 HLG display gain follows scene luminance with black adjustment in signal space", "[gpu][color]") {
    const auto peak = GENERATE(500.0F, 1000.0F, 2000.0F);
    const auto black = GENERATE(0.0, 0.005);
    const auto inverted = GENERATE(0U, 1U);
    constexpr auto white = 200.0F;
    constexpr packed_float3 luma{.x = 0.2627F, .y = 0.6780F, .z = 0.0593F};
    constexpr std::array signals{std::array{0.4999F, 0.5F, 0.5001F, 1.0F}, std::array{0.75F, 0.25F, 0.875F, 0.25F}, gray(0.0), gray(0.25), gray(1.0)};
    const double gamma = 1.2 + 0.42 * std::log10(double(peak) / 1000.0);
    const double lift = std::sqrt(3.0 * std::pow(black / double(peak), 1.0 / gamma));
    const double span = 1.0 - lift;
    const auto displayed = [=](const std::array<float, 4>& signal) {
        const auto scene = [=](float code) { return hlg_scene(span * double(code) + lift); };
        const double red = scene(signal[0]);
        const double green = scene(signal[1]);
        const double blue = scene(signal[2]);
        const double luminance = double(luma.x) * red + double(luma.y) * green + double(luma.z) * blue;
        const double gain = luminance > 0.0 ? std::pow(luminance, gamma - 1.0) * double(peak) / double(white) : 0.0;
        return std::array{float(red * gain), float(green * gain), float(blue * gain), signal[3]};
    };
    const auto affine = [](double gain, double offset) static {
        const auto scale = static_cast<float>(gain);
        const auto bias = static_cast<float>(offset);
        return Instruction<Affine_parameters>{.parameters = {.matrix = {.rows = {{scale, 0, 0, 0}, {0, scale, 0, 0}, {0, 0, scale, 0}, {bias, bias, bias, 1}}}}};
    };

    const struct {
        Instruction<Affine_parameters> before;
        Instruction<Transfer_hlg_parameters> transfer;
        Instruction<Affine_parameters> after;
    } steps{
        .before = inverted != 0U ? affine(span, lift) : affine(1.0, 0.0),
        .transfer = {.parameters = {.transfer = {.inverted = inverted}, .range = {.white = white, .peak = peak}, .luminance = luma}},
        .after = inverted != 0U ? affine(1.0, 0.0) : affine(1.0 / span, -lift / span)
    };

    const auto display = std::apply([&](const auto&... signal) { return std::array{displayed(signal)...}; }, signals);
    const auto& input = inverted == 0U ? display : signals;
    const auto actual =
        with_image(input.size(), 1U, [&](const Image& image) { return image.color_program(std::vector<std::string>{"affine", "transfer_hlg", "affine"}, image.uniform(steps), std::span{input}); });
    CAPTURE(peak, black, inverted);
    const auto& expected = inverted == 0U ? signals : display;
    CHECK_THAT(actual | std::views::join, Catch::Matchers::RangeEquals(expected | std::views::join, test::Tolerance{.absolute = 2e-6, .relative = 2e-5}));
}

TEST_CASE("HLG decodes negative signal channels to black", "[gpu][color]") {
    const Transfer_hlg_parameters settings{.transfer = {.inverted = 1}, .range = {.white = 200, .peak = 1000}, .luminance = {.x = 0.2627F, .y = 0.6780F, .z = 0.0593F}};
    const auto actual = transform_row("transfer_hlg", settings, std::views::single(std::array{-0.25F, 0.5F, 0.5F, 1.0F})).front();
    const double scene = hlg_scene(0.5);
    const double level = scene * std::pow((0.6780 + 0.0593) * scene, 0.2) * 1000 / 200;
    CHECK_THAT(actual, Catch::Matchers::RangeEquals(std::array{0.0, level, level, 1.0}, test::Tolerance{.absolute = 2e-6, .relative = 2e-5}));
}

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
    gray_transfer("transfer_aces_cc", Transfer_parameters{.inverted = inverted}, light, sample, {.absolute = 1e-7, .relative = 2e-5});
}

TEST_CASE("An absent ACEScc channel stays absent without poisoning the other channels", "[gpu][color]") {
    const auto inverted = GENERATE(0U, 1U);
    const std::array signal{0.5F, std::numeric_limits<float>::quiet_NaN(), 0.25F, 1.0F};
    const auto actual = transform_row("transfer_aces_cc", Transfer_parameters{.inverted = inverted}, std::views::single(signal)).front();
    const auto expected = inverted == 0 ? std::array{(std::log2(0.5) + 9.72) / 17.52, (std::log2(0.25) + 9.72) / 17.52} : std::array{std::exp2(0.5 * 17.52 - 9.72), std::exp2(0.25 * 17.52 - 9.72)};
    CAPTURE(inverted);
    CHECK(std::isnan(actual[1]));
    CHECK_THAT((std::array{actual[0], actual[2]}), Catch::Matchers::RangeEquals(expected, test::Tolerance{.absolute = 1e-7, .relative = 2e-5}));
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
    CAPTURE(inverted);
    const auto sample = [&](double value) { return inverted == 0 ? std::pair{value, signal(value)} : std::pair{signal(value), value}; };
    gray_transfer("log", settings, lights, sample, {.absolute = 2e-6, .relative = 2e-5});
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
    CAPTURE(mirror, pass, toe, forward);
    const auto sample = [&](double value) {
        const auto encoded = signal(value);
        const auto decoded = mirror || pass || toe ? value : std::max(value, 0.0);
        return forward != 0 ? std::pair{value, encoded} : std::pair{encoded, decoded};
    };
    gray_transfer("exponent", settings, lights, sample, {.absolute = 2e-6, .relative = 2e-5});
}

}
