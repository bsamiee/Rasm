#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <array>
#include <cstddef>
#include <cstdint>
#include <ranges>
#include <vector>

#include "graphics/imaging/camera/sensors.h"
#include "metal/operation.hxx"
#include "testing/tolerance.hxx"

namespace imaging {

namespace {

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr float pitch = 2.0F;
constexpr std::array gray_card{0.18F, 0.18F, 0.18F, 1.0F};

auto quiet(std::uint32_t rows) -> imaging_sensor_capture {
    return {
        .sensor =
            {.response = {{0.2388F, 0.0844F, 0.0575F, 0.0F}, {0.0523F, 0.7338F, 0.2139F, 0.0F}, {0.0108F, 0.1294F, 0.5805F, 0.0F}},
                .filter = imaging_sensor_filter_bayer,
                .pitch = pitch,
                .efficiency = 0.5F,
                .well = 1.0e+9F,
                .speed = 1.0e+6F,
                .bits = 24.0F,
                .excess = 1.0F,
                .doubling = 10.0F},
        .development = {.detail = 0.65F, .screen = {.x = 1.0F, .y = 1.0F, .z = 1.0F}},
        .exposure = {.shutter = {.seconds = 0.01F}, .sensitivity = 0.001F, .transmission = 1.0F},
        .height = 1.0e-6F * pitch * static_cast<float>(rows),
        .temperature = 293.0F,
        .seed = {.seed = 7, .draw = 1U, .stream = 0U},
        .working = shading_color_gamut_rec709
    };
}

auto taken(const imaging_sensor_capture& capture, std::uint32_t width, std::uint32_t height) -> std::vector<std::array<float, 4>> {
    @autoreleasepool {
        const test::metal::Operation_stage stage{width, height};
        return stage.picture(
            imaging_sensor_plan, capture, imaging_sensor_role_raw, {{.role = imaging_sensor_role_scene, .object = stage.plane([](std::uint32_t, std::uint32_t) static { return gray_card; })}});
    }
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A part of a picture is exposed as it is in the whole one, bands and flaws included", "[gpu][camera]") {
    constexpr std::uint32_t side = 64;
    constexpr std::uint32_t half = side / 2U;
    auto capture = quiet(side);
    capture.sensor.unequal = 0.02F;
    capture.flicker = {.depth = {.x = 0.8F, .y = 0.8F, .z = 0.8F}, .frequency = 120.0F};
    capture.exposure.shutter = {.seconds = 0.001F, .readout = {0.0F, 0.02F}};
    const auto whole = taken(capture, side, side);
    capture.whole = {.x = side, .y = side};
    capture.origin = {.y = half};
    const auto reading = std::views::transform([](const std::array<float, 4>& texel) static { return texel[0]; });
    CHECK_THAT(taken(capture, side, half) | reading, Catch::Matchers::RangeEquals(whole | std::views::drop(std::size_t{side} * half) | reading, test::Tolerance{.absolute = 1e-6}));
}

}
