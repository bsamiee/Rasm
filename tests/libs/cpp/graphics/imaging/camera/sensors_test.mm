#include <array>
#include <cstddef>
#include <cstdint>
#include <ranges>
#include <span>
#include <vector>

#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include "graphics/imaging/camera/sensors.h"
#include "graphics/shading/color/spaces.h"
#include "metal/operation.hxx"
#include "testing/tolerance.hxx"

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A part of a picture is exposed as it is in the whole one, bands and flaws included", "[gpu][camera]") {
    constexpr auto side = 64U;
    constexpr auto half = side / 2U;
    constexpr float pitch = 2.0F;
    imaging_sensor_capture capture{
        .sensor =
            {.response = {{0.2388F, 0.0844F, 0.0575F, 0.0F}, {0.0523F, 0.7338F, 0.2139F, 0.0F}, {0.0108F, 0.1294F, 0.5805F, 0.0F}},
                .filter = imaging_sensor_filter_bayer,
                .pitch = pitch,
                .efficiency = 0.5F,
                .well = 1.0e+9F,
                .speed = 1.0e+6F,
                .bits = 24.0F,
                .excess = 1.0F,
                .doubling = 10.0F,
                .unequal = 0.02F},
        .flicker = {.depth = {.x = 0.8F, .y = 0.8F, .z = 0.8F}, .frequency = 120.0F},
        .development = {.detail = 0.65F, .screen = {.x = 1.0F, .y = 1.0F, .z = 1.0F}},
        .exposure = {.shutter = {.seconds = 0.001F, .readout = {0.0F, 0.02F}}, .sensitivity = 0.001F, .transmission = 1.0F},
        .height = 1.0e-6F * pitch * side,
        .temperature = 293.0F,
        .seed = {.seed = 7, .draw = 1U, .stream = 0U},
        .working = shading_color_gamut_rec709
    };
    const auto taken = [&](std::uint32_t columns, std::uint32_t rows) {
        return test::metal::with_stage(columns, rows, [&](const test::metal::Operation_stage& stage) {
            const auto card = stage.plane([&](std::uint32_t x, std::uint32_t) {
                const float light = 0.18F + static_cast<float>(x + capture.origin.x) / side;
                return std::array{light, light, light, 1.0F};
            });
            return stage.picture<float>(imaging_sensor_plan, capture, imaging_sensor_role_raw, {{.role = imaging_sensor_role_scene, .object = card}});
        });
    };
    const auto whole = taken(side, side);
    capture.whole = {.x = side, .y = side};
    capture.origin = {.y = half};
    CHECK_THAT(taken(side, half), Catch::Matchers::RangeEquals(whole | std::views::drop(std::size_t{side} * half), test::Tolerance{.absolute = 1e-6}));
    capture.sensor.smear = 0.1F;
    capture.origin = {};
    const auto smeared = taken(side, side);
    capture.origin = {.x = half};
    const auto right =
        std::views::indices(side) | std::views::transform([&](std::size_t row) { return std::span{smeared}.subspan(row * side + half, half); }) | std::views::join | std::ranges::to<std::vector>();
    CHECK_THAT(taken(half, side), Catch::Matchers::RangeEquals(right, test::Tolerance{.absolute = 1e-6}));
}

}
