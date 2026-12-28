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
#include <numbers>
#include <ranges>
#include <vector>

#include "metal/operation.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/camera/sensors.h"
}

namespace imaging {

namespace {

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr float pitch = 2.0F;
constexpr std::array gray_card{0.18F, 0.18F, 0.18F, 1.0F};

auto quiet(imaging_sensor_filter filter, std::uint32_t rows) -> imaging_sensor_capture {
    return {
        .sensor =
            {.response = {{0.2388F, 0.0844F, 0.0575F, 0.0F}, {0.0523F, 0.7338F, 0.2139F, 0.0F}, {0.0108F, 0.1294F, 0.5805F, 0.0F}},
                .filter = filter,
                .pitch = pitch,
                .efficiency = 0.5F,
                .well = 1.0e+9F,
                .speed = 1.0e+6F,
                .bits = 24.0F,
                .excess = 1.0F,
                .doubling = 10.0F},
        .development = {.detail = 0.65F, .screen = {1.0F, 1.0F, 1.0F}},
        .exposure = {.shutter = {.seconds = 0.01F}, .sensitivity = 0.001F, .transmission = 1.0F},
        .height = 1.0e-6F * pitch * static_cast<float>(rows),
        .temperature = 293.0F,
        .seed = {.seed = 7, .draw = 1U, .stream = 0U},
        .working = rec709_gamut
    };
}

auto taken(const imaging_sensor_capture& capture, imaging_sensor_role role, std::uint32_t width, std::uint32_t height, const std::array<float, 4>& card = gray_card)
    -> std::vector<std::array<float, 4>> {
    @autoreleasepool {
        const test::metal::Operation_stage stage{width, height};
        return stage.picture(imaging_sensor_plan, capture, role, {{.role = imaging_sensor_role_scene, .object = stage.plane([&](std::uint32_t, std::uint32_t) { return card; })}});
    }
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("An even card varies from sensel to sensel by its photons and by the noise of reading", "[gpu][camera]") {
    const auto [speed, read] = GENERATE(table<float, float>({{100.0F, 0.0F}, {100.0F, 40.0F}, {3200.0F, 5.0F}, {51200.0F, 0.0F}}));
    CAPTURE(speed, read);
    constexpr double photons = 10821.0;
    constexpr std::uint32_t height = 96;
    auto capture = quiet(imaging_sensor_filter_none, height);
    capture.sensor.well = 1.0e+5F;
    capture.sensor.read = read;
    capture.exposure.sensitivity = speed;
    const auto electrons = taken(capture, imaging_sensor_role_raw, 128U, height)
                           | std::views::transform([&](const std::array<float, 4>& texel) { return double{texel[0]} * double{capture.sensor.well}; })
                           | std::ranges::to<std::vector>();
    const auto count = static_cast<double>(electrons.size());
    const auto mean = std::ranges::fold_left(electrons, 0.0, std::plus{}) / count;
    const auto variance = std::ranges::fold_left(electrons, 0.0, [&](double sum, double held) { return sum + (held - mean) * (held - mean); }) / count;
    const auto arriving = 10.0 / double{speed} * photons * double{capture.sensor.efficiency} * double{pitch} * double{pitch};
    const auto expected = arriving + double{read} * double{read};
    CHECK_THAT(mean, Catch::Matchers::WithinAbs(arriving, 5.0 * std::sqrt(expected / count) + 0.01));
    CHECK_THAT(variance, Catch::Matchers::WithinRel(expected, 0.08));
}

TEST_CASE("Rows read in turn band under a flashing lamp, and not where the shutter stays open for whole cycles", "[gpu][camera]") {
    const auto seconds = GENERATE(0.0025F, 0.005F, 0.02F);
    CAPTURE(seconds);
    constexpr std::uint32_t rows = 64;
    constexpr double cycles = 100.0;
    constexpr double line = 1.0e-4;
    auto capture = quiet(imaging_sensor_filter_none, rows);
    capture.exposure.shutter = {.seconds = seconds, .phase = 0.5F, .readout = {0.0F, static_cast<float>(line * rows)}};
    const auto steady = taken(capture, imaging_sensor_role_raw, 1U, rows);
    capture.flicker = {.depth = {1.0F, 1.0F, 1.0F}, .frequency = static_cast<float>(cycles), .start = static_cast<float>(line * (rows - 1U) / 2.0)};
    const auto flashing = taken(capture, imaging_sensor_role_raw, 1U, rows);
    std::ranges::for_each(std::views::indices(rows), [&](std::uint32_t row) {
        CAPTURE(row);
        constexpr double turn = 2.0 * std::numbers::pi * cycles;
        const auto opened = line * row;
        const auto share = 1.0 + (std::sin(turn * (opened + double{seconds})) - std::sin(turn * opened)) / (turn * double{seconds});
        CHECK_THAT(double{flashing[row][0]} / double{steady[row][0]}, Catch::Matchers::WithinAbs(share, 2e-3));
    });
}

TEST_CASE("An even color comes back from every filter array as it was", "[gpu][camera]") {
    const auto filter = GENERATE(imaging_sensor_filter_bayer, imaging_sensor_filter_quad_bayer, imaging_sensor_filter_x_trans, imaging_sensor_filter_layered);
    const auto detail = GENERATE(0.0F, 1.0F);
    CAPTURE(int(filter), detail);
    constexpr std::uint32_t side = 18;
    constexpr std::array color{0.3F, 0.18F, 0.06F, 1.0F};
    auto capture = quiet(filter, side);
    capture.development.detail = detail;
    std::ranges::for_each(
        taken(capture, imaging_sensor_role_picture, side, side, color), [&](const std::array<float, 4>& texel) { CHECK_THAT(texel, Catch::Matchers::RangeEquals(color, test::Tolerance{1e-3})); });
}

TEST_CASE("A part of a picture is exposed as it is in the whole one, bands and flaws included", "[gpu][camera]") {
    constexpr std::uint32_t side = 64;
    constexpr std::uint32_t half = side / 2U;
    auto capture = quiet(imaging_sensor_filter_bayer, side);
    capture.sensor.unequal = 0.02F;
    capture.flicker = {.depth = {0.8F, 0.8F, 0.8F}, .frequency = 120.0F};
    capture.exposure.shutter = {.seconds = 0.001F, .readout = {0.0F, 0.02F}};
    const auto whole = taken(capture, imaging_sensor_role_raw, side, side);
    capture.whole = {side, side};
    capture.origin = {0U, half};
    const auto reading = std::views::transform([](const std::array<float, 4>& texel) static { return texel[0]; });
    CHECK_THAT(taken(capture, imaging_sensor_role_raw, side, half) | reading, Catch::Matchers::RangeEquals(whole | std::views::drop(std::size_t{side} * half) | reading, test::Tolerance{1e-6}));
}

}
