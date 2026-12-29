#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <cmath>

#include "graphics/viewport/measures.h"
#include "graphics/viewport/plans.h"
#include "graphics/viewport/view.h"
#include "scene.hxx"

namespace graphics::viewport {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Two objects that meet read their own slope and no bend up to the border, down to a sliver of one pixel", "[gpu]") {
    const Scene scene;
    const auto sliver = [center = scene.x(20U), half = scene.pitch / 2](float x) { return std::abs(x - center) < half; };
    const auto place = scene.placed([&](float x, float y) { return sliver(x) ? (0.5F * y) - 8 : (0.5F * std::max(x, 0.0F)) - 10; });
    const auto names = scene.named([&](float x, float) { return viewport_identity{.object = sliver(x) ? 3U : x < 0 ? 1U : 2U, .material = 1}; });
    const auto read = [&](viewport_reading reading) {
        const viewport_measuring measuring{.measure = {.camera = scene.camera(), .reading = reading, .axis = {.x = 0, .y = 0, .z = 1}, .tolerance = 0.01F, .reach = 0.3F}};
        return scene.picture(viewport_measure_plan, measuring, viewport_measure_role_picture, {place, names});
    };
    scene.each_pixel(
        [](float x, float, const auto& angle, const auto& bend) static {
            CHECK_THAT(angle[0], Catch::Matchers::WithinAbs(x < 0 ? 0 : std::atan(0.5), 1e-4));
            CHECK_THAT(bend[0], Catch::Matchers::WithinAbs(0, 1e-3));
        },
        read(viewport_reading_angle),
        read(viewport_reading_curvature));
}

}
