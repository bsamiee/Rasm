#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <initializer_list>
#include <numbers>
#include <vector>

#include "metal/image.hpp"
#include "metal/operation.hpp"
#include "scene.hpp"

extern "C" {
#include "graphics/shading/light/sources.h"
#include "graphics/viewport/measures.h"
#include "graphics/viewport/plans.h"
#include "graphics/viewport/view.h"
}

namespace imaging {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr NSUInteger side = 32U;
constexpr float diagonal = std::numbers::sqrt2_v<float> / 2;

auto measured(const Scene& scene, viewport_reading reading, std::initializer_list<test::metal::Supplied> supplied, float aspect = 1, const std::vector<metal_light>& lamps = {})
    -> std::vector<std::array<float, 4>> {
    const viewport_measuring measuring{
        .measure =
            {.camera = scene.camera(),
                .reading = reading,
                .axis = {.x = 0, .y = 0, .z = 1},
                .north = {.x = 0, .y = 1, .z = 0},
                .origin = {.x = 0, .y = 0, .z = -10},
                .tolerance = 0.01F,
                .reach = 0.3F,
                .ambient = 0,
                .aspect = aspect,
                .lamps = static_cast<std::uint32_t>(lamps.size())},
        .lamps = lamps.data()
    };
    return scene.stage.picture(viewport_measure_plan, measuring, viewport_measure_role_picture, supplied);
}

auto numbered(std::uint32_t object) -> viewport_identity { return {.object = object, .material = 1, .cut = 0}; }

auto scattered(float x, float y, float turn) -> float {
    const float place = std::sin((x * 127.1F) + (y * 311.7F) + turn) * 43758.547F;
    return place - std::floor(place) - 0.5F;
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A slope reads its angle and heading, and flat ground has no heading", "[gpu]") {
    const auto rise = GENERATE(0.0F, 0.5F, 2.0F);
    CAPTURE(rise);
    with_image(side, side, [rise](const Image& image) {
        const Scene scene{.image = image};
        const auto slope = scene.placed([rise](float x, float) { return (rise * x) - 10; });
        const auto headings = measured(scene, viewport_reading_heading, {slope});
        const auto heights = measured(scene, viewport_reading_height, {slope});
        image.each_pixel(measured(scene, viewport_reading_angle, {slope}), [&](NSUInteger x, NSUInteger y, const std::array<float, 4>& texel) {
            CAPTURE(x, y);
            CHECK_THAT(texel[0], Catch::Matchers::WithinAbs(std::atan(rise), 1e-4));
            CHECK(texel[1] == 1.0F);
            const float heading = headings[(y * side) + x][0];
            CHECK((rise == 0 ? std::isnan(heading) : std::abs(heading - (std::numbers::pi_v<float> / 2)) < 1e-4F));
            CHECK_THAT(heights[(y * side) + x][0], Catch::Matchers::WithinAbs(rise * scene.surface().x(x), 1e-4));
        });
    });
}

TEST_CASE("A normal keeps the side it was drawn on where it leans past the eye, and turns where the back is seen", "[gpu]") {
    const auto [slope, normal, angle] = GENERATE(
        table<float, std::array<float, 4>, double>({{20, {-0.9998F, 0, -0.02F, 0}, (std::numbers::pi / 2) + 0.02}, {0, {0, 0, -1, 0}, 0}, {1, {diagonal, 0, -diagonal, 0}, std::numbers::pi / 4}}));
    CAPTURE(slope, angle);
    with_image(side, side, [slope, normal, angle](const Image& image) {
        const Scene scene{.image = image};
        const auto place = scene.placed([slope](float x, float) { return (slope * x) - 100; });
        image.each_pixel(measured(scene, viewport_reading_angle, {place, scene.even(viewport_surface_role_normals, normal)}), [&](NSUInteger x, NSUInteger y, const std::array<float, 4>& texel) {
            CAPTURE(x, y);
            CHECK_THAT(texel[0], Catch::Matchers::WithinAbs(angle, 1e-3));
        });
    });
}

TEST_CASE("Two objects that meet read their own slope and no bend up to the border, down to a sliver of one pixel", "[gpu]") {
    constexpr NSUInteger sliver = 20U;
    with_image(side, side, [](const Image& image) static {
        const Scene scene{.image = image};
        const auto column = [&](float x) { return static_cast<NSUInteger>(std::lround((x / scene.surface().pitch) + (static_cast<float>(side) / 2) - 0.5F)); };
        const auto object = [](NSUInteger x) static { return x == sliver ? 3U : x < side / 2 ? 1U : 2U; };
        const auto place = scene.placed([&](float x, float y) {
            const auto held = object(column(x));
            return held == 1U ? -10.0F : held == 2U ? (0.5F * x) - 10 : (0.5F * y) - 8;
        });
        const auto names = scene.named([&](NSUInteger x, NSUInteger) { return numbered(object(x)); });
        const auto bends = measured(scene, viewport_reading_curvature, {place, names});
        image.each_pixel(measured(scene, viewport_reading_angle, {place, names}), [&](NSUInteger x, NSUInteger y, const std::array<float, 4>& texel) {
            CAPTURE(x, y);
            CHECK_THAT(texel[0], Catch::Matchers::WithinAbs(x < side / 2 ? 0 : std::atan(0.5), 1e-4));
            CHECK_THAT(bends[(y * side) + x][0], Catch::Matchers::WithinAbs(0, 1e-3));
        });
    });
}

TEST_CASE("A part reads how far it lies behind the scene and nothing where it stands in front, wherever a parallel view stands", "[gpu]") {
    const auto away = GENERATE(10.0F, 1000.0F);
    CAPTURE(away);
    with_image(side, side, [away](const Image& image) {
        const Scene scene{.image = image};
        const auto front = scene.placed([away](float x, float) { return x < 0 ? -away : -away - 4; }, viewport_measure_role_scene);
        image.each_pixel(measured(scene, viewport_reading_hidden, {scene.flat(-away - 2), front}), [&](NSUInteger x, NSUInteger y, const std::array<float, 4>& texel) {
            CAPTURE(x, y);
            CHECK((scene.surface().x(x) < 0 ? std::abs(texel[0] - 2) < 1e-3F : std::isnan(texel[0])));
        });
    });
}

TEST_CASE("A cylinder reads one over its radius, below zero from inside, and a tilted plane reads none", "[gpu]") {
    constexpr float radius = 4;
    const auto [bend, tilt] = GENERATE(table<float, float>({{1, 0}, {-1, 0}, {0, 0.7F}}));
    CAPTURE(bend, tilt);
    with_image(side, side, [bend, tilt](const Image& image) {
        const Scene scene{.image = image};
        const auto place = scene.placed([=](float x, float y) { return (bend * std::sqrt((radius * radius) - (x * x))) + (tilt * y) - 10; });
        const auto normals = scene.turned([=](float x, float) {
            const float lean = bend * x / radius;
            const float length = std::hypot(1.0F, tilt);
            return std::array{lean, -tilt / length, std::sqrt(1 - (lean * lean)) / length, 0.0F};
        });
        image.each_pixel(measured(scene, viewport_reading_curvature, {place, normals}), [&](NSUInteger x, NSUInteger y, const std::array<float, 4>& texel) {
            const bool inside = x > 4 && x < side - 5 && y > 4 && y < side - 5;
            CAPTURE(x, y);
            CHECK((!inside || std::abs(texel[0] - (bend / radius)) < 0.05F / radius));
        });
    });
}

TEST_CASE("Light over flat ground is 1 on the flat and rises as a slope turns to the lamp", "[gpu]") {
    const auto aspect = GENERATE(0.0F, 1.0F);
    CAPTURE(aspect);
    with_image(side, side, [aspect](const Image& image) {
        const Scene scene{.image = image};
        const metal_light sun{.shape = metal_light_shape_distant, .center = {.x = diagonal, .y = 0, .z = diagonal}, .angular_radius = 0.001F, .radiance = {.x = 1000, .y = 1000, .z = 1000}};
        const auto lit = [&](std::array<float, 4> normal) {
            return measured(scene, viewport_reading_light, {scene.flat(), scene.even(viewport_surface_role_normals, normal)}, aspect, {sun}).front()[0];
        };
        CHECK_THAT(lit({0, 0, 1, 0}), Catch::Matchers::WithinAbs(1.0, 1e-3));
        CHECK_THAT(lit({diagonal, 0, diagonal, 0}), Catch::Matchers::WithinAbs(std::numbers::sqrt2, 1e-2));
        CHECK_THAT(lit({0, diagonal, diagonal, 0}), Catch::Matchers::WithinAbs(aspect * diagonal, 1e-2));
    });
}

TEST_CASE("A noisy scan with gaps takes the normal of the wall it was taken from", "[gpu]") {
    const auto [across, down] = GENERATE(table<float, float>({{0, 0}, {0.5F, 0}, {-0.4F, 1.5F}}));
    CAPTURE(across, down);
    with_image(side, side, [across, down](const Image& image) {
        const Scene scene{.image = image};
        const auto scan = scene.plane(viewport_surface_role_positions, [=](float x, float y) {
            const float height = (across * x) + (down * y) - 10 + (0.02F * scattered(x, y, 0));
            return scattered(x, y, 1) > -0.1F ? std::array{x, y, height, 1.0F} : std::array{0.0F, 0.0F, 0.0F, 0.0F};
        });
        const viewport_normal_fit fit{.camera = scene.camera(), .reach = 0.8F, .samples = 64};
        const float length = std::hypot(across, down, 1.0F);
        image.each_pixel(scene.stage.picture(viewport_normal_plan, fit, viewport_normal_role_picture, {scan}), [&](NSUInteger x, NSUInteger y, const std::array<float, 4>& texel) {
            const bool inside = std::min(x, y) > 5 && std::max(x, y) < side - 6;
            const bool covered = texel[0] != 0 || texel[1] != 0 || texel[2] != 0;
            const float aligned = ((texel[2] - (across * texel[0]) - (down * texel[1])) / length);
            CAPTURE(x, y, aligned);
            CHECK((!inside || !covered || aligned > std::cos(0.05F)));
        });
    });
}

}
