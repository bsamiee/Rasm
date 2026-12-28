#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <numbers>

#include "metal/image.hpp"
#include "metal/operation.hpp"

extern "C" {
#include "graphics/imaging/camera/defocus.h"
#include "graphics/imaging/camera/lens.h"
#include "graphics/imaging/camera/vignetting.h"
}

namespace {

using Catch::Matchers::WithinAbs;
using Catch::Matchers::WithinRel;

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr std::uint32_t view_width = 120;
constexpr std::uint32_t view_height = 96;

auto view_camera(float rise) -> Lens {
    return {
        .projection = {.kind = shading_camera_projection_rectilinear, .width = view_width, .height = view_height, .center = {0.0F, rise}, .size = {1.0F, 0.8F}},
        .focus = {.focal_length = 0.15F, .f_number = 5.6F, .sensor_height = 0.12F, .distance = 14.0F},
        .pupil = {.iris = {.blades = 6, .roundness = 1.0F, .squeeze = 1.0F, .circumradius = 1.0F}}
    };
}

auto slope_at(const Lens& lens, std::size_t x, std::size_t y) -> std::array<double, 2> {
    const auto& window = lens.projection;
    return {
        double{window.center.x} + ((static_cast<double>(x) + 0.5) / view_width - 0.5) * double{window.size.x},
        double{window.center.y} - ((static_cast<double>(y) + 0.5) / view_height - 0.5) * double{window.size.y}
    };
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A lens turned to a leaning facade is sharp from pavement to cornice, shifted or not", "[gpu][camera]") {
    const auto rise = GENERATE(0.0F, 0.35F);
    const auto lean = GENERATE(0.0, 0.35);
    CAPTURE(rise, lean);
    const std::array normal{std::sin(0.5), std::cos(0.5) * std::sin(lean), std::cos(0.5) * std::cos(lean)};
    @autoreleasepool {
        const test::metal::Operation_stage stage{view_width, view_height};
        auto lens = view_camera(rise);
        lens.focus.tilt = {lens_tilt(lens.focus, static_cast<float>(normal[0]), static_cast<float>(normal[2])), lens_tilt(lens.focus, static_cast<float>(normal[1]), static_cast<float>(normal[2]))};
        const auto facade = stage.plane([&](std::uint32_t x, std::uint32_t y) {
            const auto [across, up] = slope_at(lens, x, y);
            const auto distance = double{lens.focus.distance} * normal[2] / (normal[2] - across * normal[0] - up * normal[1]);
            return std::array{static_cast<float>(distance), 0.0F, 0.0F, 1.0F};
        });
        const imaging_defocus_shot shot{
            .defocus = {.lens = lens, .strength = {1.0F, 1.0F}, .channel_scale = {1.0F, 1.0F, 1.0F, 1.0F}, .limit = 0.5F, .detail = 8.0F, .border = metal_wrap_mode_code_clamp}
        };
        const auto radii = stage.picture(imaging_defocus_plan, shot, imaging_defocus_role_radius, {{.role = imaging_defocus_role_depth, .object = facade}});
        CHECK(std::ranges::all_of(radii, [](const auto& texel) static { return std::abs(texel[0]) < 0.02F; }));
    }
}

TEST_CASE("Corners darken about the axis of the glass, which shift and tilt move over the picture", "[gpu][camera]") {
    const auto [rise, turn] = GENERATE(table<float, float>({{0.0F, 0.0F}, {0.3F, 0.0F}, {0.0F, -0.2F}, {0.3F, 0.1F}}));
    CAPTURE(rise, turn);
    imaging::with_image(view_width, view_height, [&](const imaging::Image& image) {
        const auto black = image.solid({0.0F, 0.0F, 0.0F, 1.0F});
        auto lens = view_camera(rise);
        lens.focus.tilt = {0.0F, turn};
        lens.pupil.barrel = 0.5F;
        const Lens_vignette vignette{.color = std::bit_cast<metal_table_texture>(black.gpuResourceID), .lens = lens, .opacity = 1.0F, .strength = 0.0F, .highlights = 0.0F};
        const auto actual = image.color_program("imaging_lens_vignette", vignette, image.solid({1.0F, 1.0F, 1.0F, 1.0F}, view_width, view_height), {black});
        const auto corner = 0.5 * std::hypot(1.0, 0.8);
        image.each_pixel(actual, [&](std::size_t x, std::size_t y, const auto& texel) {
            CAPTURE(x, y);
            const auto [across, up] = slope_at(lens, x, y);
            const auto shift = std::min(0.5 * std::hypot(across, up - std::tan(double{turn})) / corner, 1.0);
            CHECK_THAT(double{texel[1]}, WithinAbs(2.0 / std::numbers::pi * (std::acos(shift) - shift * std::sqrt(1.0 - shift * shift)), 2e-3));
        });
    });
}

TEST_CASE("The exposure a meter of the common constant 12.5 gives records a gray card as 0.18, whatever stop, time and speed it is split into", "[camera]") {
    const auto [f_number, seconds, blades, sensitivity] = GENERATE(table<float, float, float, float>({{1.4F, 0.002F, 0.0F, 100.0F}, {16.0F, 0.5F, 0.0F, 100.0F}, {5.6F, 0.004F, 0.5F, 3200.0F}}));
    CAPTURE(f_number, seconds, blades, sensitivity);
    auto lens = view_camera(0.0F);
    lens.focus.distance = 1.0e+9F;
    lens.focus.f_number = f_number;
    lens.exposure = {.shutter = {.seconds = seconds, .opening = blades, .closing = blades}, .sensitivity = sensitivity, .transmission = 1.0F};
    const auto open = double{seconds} * (1.0 - double{blades});
    const auto card = 12.5 * double{f_number} * double{f_number} / (open * double{sensitivity});
    CHECK_THAT(card * double{lens_exposed(lens)}, WithinRel(0.18, 0.02));
}
