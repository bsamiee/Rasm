#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <numbers>
#include <ranges>
#include <span>
#include <string>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "graphics/scheduling/plan.hpp"
#include "metal/image.hpp"
#include "metal/operation.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/camera/sensors.h"
}

namespace imaging {

namespace {

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr float pitch = 2.0F;
constexpr float efficiency = 0.5F;
constexpr double daylight_photons = 10821.0;

auto quiet(imaging_sensor_filter filter, NSUInteger rows) -> imaging_sensor_capture {
    return {
        .sensor =
            {.response = {{0.2388F, 0.0844F, 0.0575F, 0.0F}, {0.0523F, 0.7338F, 0.2139F, 0.0F}, {0.0108F, 0.1294F, 0.5805F, 0.0F}},
                .filter = filter,
                .pitch = pitch,
                .efficiency = efficiency,
                .well = 1.0e+9F,
                .speed = 1.0e+6F,
                .bits = 24.0F,
                .excess = 1.0F,
                .doubling = 10.0F},
        .flicker = {},
        .development = {.detail = 0.65F, .screen = {1.0F, 1.0F, 1.0F}},
        .exposure = {.shutter = {.seconds = 0.01F, .opening = 0.0F, .closing = 0.0F, .phase = 0.0F, .readout = {}}, .sensitivity = 0.001F, .transmission = 1.0F},
        .height = 1.0e-6F * pitch * static_cast<float>(rows),
        .bias = 0.0F,
        .temperature = 293.0F,
        .rows = static_cast<std::uint32_t>(rows),
        .seed = {.seed = 7, .draw = 1U, .stream = 0U},
        .whole = {static_cast<std::uint32_t>(rows), static_cast<std::uint32_t>(rows)},
        .working = rec709_gamut
    };
}

auto passes(const imaging_sensor_capture& capture, std::uint64_t held) -> std::vector<std::string> {
    const scheduling_request request{.width = 96U, .height = 64U, .held = held};
    std::vector<std::max_align_t> storage(imaging_sensor_plan(&capture, &request, nullptr, 0U, nullptr) / sizeof(std::max_align_t) + 1U);
    REQUIRE(imaging_sensor_plan(&capture, &request, storage.data(), storage.size() * sizeof(std::max_align_t), nullptr) > 0U);
    const auto& plan = *static_cast<const scheduling_plan*>(__builtin_assume_aligned(storage.data(), alignof(scheduling_plan)));
    return data::outcomes::borrowed(plan.passes, plan.pass_count)
           | std::views::transform([](const scheduling_pass& pass) static { return std::string{pass.function}; })
           | std::ranges::to<std::vector>();
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("An even card varies from sensel to sensel by its photons and by the noise of reading", "[gpu][camera]") {
    const auto [speed, read] = GENERATE(table<float, float>({{100.0F, 0.0F}, {100.0F, 40.0F}, {3200.0F, 5.0F}, {51200.0F, 0.0F}}));
    CAPTURE(speed, read);
    constexpr NSUInteger width = 128;
    constexpr NSUInteger height = 96;
    with_image(width, height, [&](const Image& image) {
        auto capture = quiet(imaging_sensor_filter_none, height);
        capture.sensor.response[1] = {0.2F, 0.7F, 0.1F, 0.0F};
        capture.sensor.well = 1.0e+5F;
        capture.sensor.read = read;
        capture.exposure.sensitivity = speed;
        const auto raw = image.pass("imaging_sensor_expose", {image.solid({0.18F, 0.18F, 0.18F, 1.0F}, width, height)}, {image.uniform(capture)});
        const auto electrons = raw | std::views::transform([&](const auto& texel) { return double{texel[0]} * double{capture.sensor.well}; }) | std::ranges::to<std::vector>();
        const auto count = static_cast<double>(electrons.size());
        const auto mean = std::ranges::fold_left(electrons, 0.0, std::plus{}) / count;
        const auto variance = std::ranges::fold_left(electrons, 0.0, [&](double sum, double held) { return sum + (held - mean) * (held - mean); }) / count;
        const auto arriving = 10.0 / double{speed} * daylight_photons * double{efficiency} * double{pitch} * double{pitch};
        const auto expected = arriving + double{read} * double{read};
        CHECK_THAT(mean, Catch::Matchers::WithinAbs(arriving, 5.0 * std::sqrt(expected / count) + 0.01));
        CHECK_THAT(variance, Catch::Matchers::WithinRel(expected, 0.08));
    });
}

TEST_CASE("Rows read in turn band under a flashing lamp, and not where the shutter stays open for whole cycles", "[gpu][camera]") {
    const auto seconds = GENERATE(0.0025F, 0.005F, 0.02F);
    CAPTURE(seconds);
    constexpr NSUInteger rows = 64;
    constexpr double cycles = 100.0;
    constexpr double line = 1.0e-4;
    with_image(1, rows, [&](const Image& image) {
        auto capture = quiet(imaging_sensor_filter_none, rows);
        capture.sensor.response[1] = {0.2F, 0.7F, 0.1F, 0.0F};
        capture.exposure.shutter = {.seconds = seconds, .opening = 0.0F, .closing = 0.0F, .phase = 0.5F, .readout = {0.0F, static_cast<float>(line * rows)}};
        capture.flicker = {.depth = {.x = 1.0F, .y = 1.0F, .z = 1.0F}, .frequency = static_cast<float>(cycles), .duty = 0.0F, .start = static_cast<float>(line * (rows - 1U) / 2.0)};
        const auto scene = image.solid({0.18F, 0.18F, 0.18F, 1.0F}, 1U, rows);
        const auto lit = image.pass("imaging_sensor_expose", {scene}, {image.uniform(capture)});
        capture.flicker.depth = {};
        const auto steady = image.pass("imaging_sensor_expose", {scene}, {image.uniform(capture)});
        image.each_pixel(lit, [&](NSUInteger, NSUInteger row, const auto& texel) {
            CAPTURE(row);
            constexpr double turn = 2.0 * std::numbers::pi * cycles;
            const auto opened = line * static_cast<double>(row);
            const auto share = 1.0 + (std::sin(turn * (opened + double{seconds})) - std::sin(turn * opened)) / (turn * double{seconds});
            CHECK_THAT(double{texel[0]} / double{steady[row][0]}, Catch::Matchers::WithinAbs(share, 2e-3));
        });
    });
}

TEST_CASE("An even color comes back from every filter array as it was", "[gpu][camera]") {
    const auto filter = GENERATE(imaging_sensor_filter_bayer, imaging_sensor_filter_quad_bayer, imaging_sensor_filter_x_trans, imaging_sensor_filter_layered);
    const auto detail = GENERATE(0.0F, 1.0F);
    CAPTURE(int(filter), detail);
    constexpr NSUInteger side = 18;
    with_image(side, side, [&](const Image& image) {
        auto capture = quiet(filter, side);
        capture.development.detail = detail;
        const auto color = std::array{0.3F, 0.18F, 0.06F, 1.0F};
        const auto scene = image.solid(color, side, side);
        const auto raw = image.pass("imaging_sensor_expose", {scene}, {image.uniform(capture)});
        image.each_pixel(image.pass("imaging_sensor_develop", {image.plane(raw, side), scene}, {image.uniform(capture)}), [&](NSUInteger x, NSUInteger y, const auto& texel) {
            CAPTURE(x, y);
            CHECK_THAT(texel, Catch::Matchers::RangeEquals(color, test::Tolerance{1e-3}));
        });
    });
}

TEST_CASE("A part of a picture is exposed as it is in the whole one, bands and flaws included", "[gpu][camera]") {
    @autoreleasepool {
        constexpr std::uint32_t side = 64U;
        constexpr std::uint32_t half = side / 2U;
        auto capture = quiet(imaging_sensor_filter_bayer, side);
        capture.sensor.unequal = 0.02F;
        capture.flicker = {.depth = {0.8F, 0.8F, 0.8F}, .frequency = 120.0F};
        capture.exposure.shutter = {.seconds = 0.001F, .readout = {0.0F, 0.02F}};
        const auto card = [](std::uint32_t, std::uint32_t) static { return std::array{0.18F, 0.18F, 0.18F, 1.0F}; };
        const auto exposed = [&](std::uint32_t height) {
            const test::metal::Operation_stage stage{side, height};
            return stage.picture(imaging_sensor_plan, capture, imaging_sensor_role_raw, {{.role = imaging_sensor_role_scene, .object = stage.plane(card)}});
        };
        const auto whole = exposed(side);
        capture.origin = {0U, half};
        const auto part = exposed(half);
        CHECK_THAT(
            part, Catch::Matchers::RangeEquals(whole | std::views::drop(std::size_t{side} * half), [](const auto& left, const auto& right) static { return std::abs(left[0] - right[0]) < 1.0e-6F; }));
    }
}

TEST_CASE("A raw picture a maker supplies is developed without an exposure", "[camera]") {
    const auto capture = quiet(imaging_sensor_filter_bayer, 64U);
    CHECK(passes(capture, 1ULL << imaging_sensor_role_scene) == std::vector<std::string>{"imaging_sensor_expose", "imaging_sensor_develop"});
    CHECK(passes(capture, 1ULL << imaging_sensor_role_raw) == std::vector<std::string>{"imaging_sensor_develop"});
}

}
