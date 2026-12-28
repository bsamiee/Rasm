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
    Lens lens{};
    lens.projection.kind = shading_camera_projection_rectilinear;
    lens.projection.width = view_width;
    lens.projection.height = view_height;
    lens.projection.center = {0.0F, rise};
    lens.projection.size = {1.0F, 0.8F};
    lens.focus = {.focal_length = 0.15F, .f_number = 5.6F, .sensor_height = 0.12F, .distance = 14.0F, .tilt = {}, .curvature = 0.0F};
    lens.pupil.iris = {.blades = 6, .rotation = 0.0F, .roundness = 1.0F, .obstruction = 0.0F, .squeeze = 1.0F, .circumradius = 1.0F};
    return lens;
}

auto slope_at(const Lens& lens, std::uint32_t x, std::uint32_t y) -> std::array<double, 2> {
    const auto& window = lens.projection;
    return {double{window.center.x} + ((x + 0.5) / view_width - 0.5) * double{window.size.x}, double{window.center.y} - ((y + 0.5) / view_height - 0.5) * double{window.size.y}};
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
            .fields = nullptr,
            .defocus = {
                .lens = lens,
                .glass = {.closing = 1.0F},
                .zone = {},
                .strength = {1.0F, 1.0F},
                .channel_scale = {1.0F, 1.0F, 1.0F, 1.0F},
                .radius = 0.0F,
                .limit = 0.5F,
                .highlights = 0.0F,
                .detail = 8.0F,
                .highlight_detail = 0.0F,
                .time = 0.0F,
                .border = metal_wrap_mode_code_clamp
            }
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
        const auto actual = image.color_program("lens_vignette", vignette, image.solid({1.0F, 1.0F, 1.0F, 1.0F}, view_width, view_height), {black});
        const auto corner = 0.5 * std::hypot(1.0, 0.8);
        image.each_pixel(actual, [&](std::size_t x, std::size_t y, const auto& texel) {
            const auto [across, up] = slope_at(lens, static_cast<std::uint32_t>(x), static_cast<std::uint32_t>(y));
            const auto shift = std::min(0.5 * std::hypot(across, up - std::tan(double{turn})) / corner, 1.0);
            const auto open = 2.0 / std::numbers::pi * (std::acos(shift) - shift * std::sqrt(1.0 - shift * shift));
            CAPTURE(x, y);
            CHECK_THAT(double{texel[1]}, WithinAbs(open, 2e-3));
        });
    });
}

TEST_CASE("A pull moves focus evenly with the ring and the opening evenly in stops, and an anamorphic view breathes less across", "[camera]") {
    const auto near = Lens_focus{.focal_length = 0.05F, .f_number = 2.0F, .sensor_height = 0.018F, .distance = 1.0F, .tilt = {}, .curvature = 0.0F};
    auto far = near;
    far.distance = 5.0F;
    far.f_number = 8.0F;
    const auto half = lens_pulled(near, far, 0.5F);
    CHECK_THAT(half.distance, WithinRel(1.0F / 0.6F, 1e-6F));
    CHECK_THAT(half.f_number, WithinRel(4.0F, 1e-6F));
    const auto closest = lens_breathing(near, 2.0F);
    const auto farthest = lens_breathing(far, 2.0F);
    CHECK_THAT(closest.x, WithinRel(0.975F, 1e-6F));
    CHECK_THAT(closest.y, WithinRel(0.95F, 1e-6F));
    CHECK(farthest.x / closest.x < farthest.y / closest.y);
}

TEST_CASE("Half the time, half the speed or a stop of opening each halve the light a lens gives", "[camera]") {
    auto lens = view_camera(0.0F);
    lens.focus.distance = 1.0e+9F;
    lens.exposure = {.shutter = {.seconds = 0.02F, .opening = 0.0F, .closing = 0.0F, .phase = 0.0F, .readout = {}}, .sensitivity = 400.0F, .transmission = 1.0F};
    const auto whole = lens_exposed(lens);
    const auto halved = [&](auto change) {
        auto dimmed = lens;
        change(dimmed);
        return lens_exposed(dimmed) / whole;
    };
    CHECK_THAT(halved([](Lens& held) static { held.exposure.shutter.seconds *= 0.5F; }), WithinRel(0.5F, 1e-5F));
    CHECK_THAT(halved([](Lens& held) static { held.exposure.shutter.opening = held.exposure.shutter.closing = 0.5F; }), WithinRel(0.5F, 1e-5F));
    CHECK_THAT(halved([](Lens& held) static { held.exposure.sensitivity *= 0.5F; }), WithinRel(0.5F, 1e-5F));
    CHECK_THAT(halved([](Lens& held) static { held.focus.f_number *= std::numbers::sqrt2_v<float>; }), WithinRel(0.5F, 1e-5F));
    lens.focus.f_number = 1.0F;
    lens.exposure = {.shutter = {.seconds = 1.0F, .opening = 0.0F, .closing = 0.0F, .phase = 0.0F, .readout = {}}, .sensitivity = 100.0F, .transmission = 1.0F};
    CHECK_THAT(lens_exposed(lens), WithinRel(0.18F * std::numbers::pi_v<float> / 4.0F * 100.0F / 10.0F, 1e-4F));
}
