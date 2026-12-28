#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <array>
#include <cmath>
#include <cstdint>
#include <initializer_list>
#include <vector>

#include "metal/operation.hxx"
#include "scene.hxx"

extern "C" {
#include "graphics/viewport/measures.h"
#include "graphics/viewport/plans.h"
#include "graphics/viewport/view.h"
}

namespace graphics::viewport {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

auto measured(const Scene& scene, viewport_reading reading, std::initializer_list<test::metal::Supplied> supplied) -> std::vector<std::array<float, 4>> {
    const viewport_measuring measuring{.measure = {.camera = scene.camera(), .reading = reading, .axis = {.x = 0, .y = 0, .z = 1}, .tolerance = 0.01F, .reach = 0.3F}};
    return scene.stage.picture(viewport_measure_plan, measuring, viewport_measure_role_picture, supplied);
}

}

// --- [TESTS] ---------------------------------------------------------------------------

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

}
