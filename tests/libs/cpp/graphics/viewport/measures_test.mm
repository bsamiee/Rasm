#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <array>
#include <cmath>
#include <cstdint>
#include <initializer_list>
#include <numbers>
#include <vector>

#include "metal/operation.hpp"
#include "scene.hpp"

extern "C" {
#include "graphics/viewport/measures.h"
#include "graphics/viewport/plans.h"
#include "graphics/viewport/view.h"
}

namespace viewport {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr float diagonal = std::numbers::sqrt2_v<float> / 2;

auto measured(const Scene& scene, viewport_reading reading, std::initializer_list<test::metal::Supplied> supplied) -> std::vector<std::array<float, 4>> {
    const viewport_measuring measuring{.measure = {.camera = scene.camera(), .reading = reading, .axis = {.x = 0, .y = 0, .z = 1}, .tolerance = 0.01F, .reach = 0.3F}};
    return scene.stage.picture(viewport_measure_plan, measuring, viewport_measure_role_picture, supplied);
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A normal keeps the side it was drawn on where it leans past the eye, and turns where the back is seen", "[gpu]") {
    const auto [slope, normal, angle] = GENERATE(
        table<float, std::array<float, 4>, double>({{20, {-0.9998F, 0, -0.02F, 0}, (std::numbers::pi / 2) + 0.02}, {0, {0, 0, -1, 0}, 0}, {1, {diagonal, 0, -diagonal, 0}, std::numbers::pi / 4}}));
    CAPTURE(slope, angle);
    const Scene scene;
    const auto place = scene.placed([slope](float x, float) { return (slope * x) - 100; });
    scene.each_pixel(measured(scene, viewport_reading_angle, {place, scene.even(viewport_surface_role_normals, normal)}), [&](std::uint32_t x, std::uint32_t y, const std::array<float, 4>& texel) {
        CAPTURE(x, y);
        CHECK_THAT(texel[0], Catch::Matchers::WithinAbs(angle, 1e-3));
    });
}

TEST_CASE("Two objects that meet read their own slope and no bend up to the border, down to a sliver of one pixel", "[gpu]") {
    const Scene scene;
    const auto object = [sliver = scene.x(20U), half = scene.pitch / 2](float x) { return std::abs(x - sliver) < half ? 3U : x < 0 ? 1U : 2U; };
    const auto place = scene.placed([&](float x, float y) { return object(x) == 1U ? -10.0F : object(x) == 2U ? (0.5F * x) - 10 : (0.5F * y) - 8; });
    const auto names = scene.named([&](float x, float) { return viewport_identity{.object = object(x), .material = 1}; });
    const auto bends = measured(scene, viewport_reading_curvature, {place, names});
    scene.each_pixel(measured(scene, viewport_reading_angle, {place, names}), [&](std::uint32_t x, std::uint32_t y, const std::array<float, 4>& texel) {
        CAPTURE(x, y);
        CHECK_THAT(texel[0], Catch::Matchers::WithinAbs(scene.x(x) < 0 ? 0 : std::atan(0.5), 1e-4));
        CHECK_THAT(bends[(y * scene.side) + x][0], Catch::Matchers::WithinAbs(0, 1e-3));
    });
}

TEST_CASE("A part reads how far it lies behind the scene and nothing where it stands in front, wherever a parallel view stands", "[gpu]") {
    const auto away = GENERATE(10.0F, 1000.0F);
    CAPTURE(away);
    const Scene scene;
    const auto front = scene.placed([away](float x, float) { return x < 0 ? -away : -away - 4; }, viewport_measure_role_scene);
    scene.each_pixel(measured(scene, viewport_reading_hidden, {scene.flat(-away - 2), front}), [&](std::uint32_t x, std::uint32_t y, const std::array<float, 4>& texel) {
        CAPTURE(x, y);
        CHECK((scene.x(x) < 0 ? std::abs(texel[0] - 2) < 1e-3F : std::isnan(texel[0])));
    });
}

}
