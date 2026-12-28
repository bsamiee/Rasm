#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <cmath>
#include <limits>

#include "metal/operation.hpp"
#include "scene.hpp"

extern "C" {
#include "graphics/shading/camera.h"
#include "graphics/viewport/plans.h"
#include "graphics/viewport/tones.h"
}

namespace viewport {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("An edge loses its stops behind a neighbor at half its distance, or in a parallel view the height of the picture in front, and leaves a floor seen at a glancing angle", "[gpu]") {
    const auto [height, kind, nearer] = GENERATE(table<float (*)(float, float), shading_camera_projection, double>(
        {{[](float x, float) static { return x < 0 ? -10.0F : -20.0F; }, shading_camera_projection_rectilinear, 3.0},
            {[](float x, float) static { return x < 0 ? -10.0F : -13.2F; }, shading_camera_projection_orthographic, 3.0},
            {[](float x, float) static { return x < 0 ? -1000.0F : -1003.2F; }, shading_camera_projection_orthographic, 3.0},
            {[](float, float y) static { return (-8 * y) - 100; }, shading_camera_projection_orthographic, 0.0}}));
    const Scene scene;
    const viewport_relief relief{.camera = scene.camera(kind), .pixel = 1, .edge = 2, .reach = std::numeric_limits<float>::infinity(), .near_radius = 1, .far_radius = 1};
    const auto actual = scene.stage.picture(viewport_relief_plan, relief, viewport_relief_role_picture, {scene.placed(height), scene.even(viewport_relief_role_color, {0.5F, 0.5F, 0.5F, 1})});
    CAPTURE(kind, nearer);
    CHECK_THAT(actual[(16U * scene.side) + 16U][0], Catch::Matchers::WithinAbs(0.5 * std::exp2(-2 * nearer / 8), 1e-3));
    CHECK_THAT(actual[(16U * scene.side) + 15U][0], Catch::Matchers::WithinAbs(0.5, 1e-3));
}

}
