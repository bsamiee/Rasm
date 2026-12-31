#include <algorithm>
#include <cmath>

#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include "graphics/viewport/measures.h"
#include "graphics/viewport/plans.h"
#include "graphics/viewport/view.h"

#include "scene.hxx"

namespace graphics::viewport {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(Scene, "Two objects that meet read their own slope and no bend up to the border, down to a sliver of one pixel", "[gpu]") {
    const auto sliver = [center = x(20U), half = pitch / 2](float at) { return std::abs(at - center) < half; };
    const auto place = placed([&](float across, float up) { return sliver(across) ? (0.5F * up) - 8 : (0.5F * std::max(across, 0.0F)) - 10; });
    const auto names = named([&](float across, float) { return viewport_identity{.object = sliver(across) ? 3U : across < 0 ? 1U : 2U, .material = 1}; });
    const auto read = [&](viewport_reading reading) {
        const viewport_measuring measuring{.measure = {.camera = camera(), .reading = reading, .axis = {.z = 1}, .tolerance = 0.01F, .reach = 0.3F}};
        return picture(viewport_measure_plan, measuring, viewport_measure_role_picture, {place, names});
    };
    each_pixel(
        [](float across, float, const auto& angle, const auto& bend) static {
            CHECK_THAT(angle[0], Catch::Matchers::WithinAbs(across < 0 ? 0 : std::atan(0.5), 1e-4));
            CHECK_THAT(bend[0], Catch::Matchers::WithinAbs(0, 1e-3));
        },
        read(viewport_reading_angle),
        read(viewport_reading_curvature));
}

}
