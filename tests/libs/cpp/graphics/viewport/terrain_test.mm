#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <array>
#include <cmath>
#include <cstdint>

#include "metal/operation.hxx"
#include "scene.hxx"

extern "C" {
#include "graphics/shading/camera.h"
#include "graphics/viewport/plans.h"
#include "graphics/viewport/terrain.h"
#include "graphics/viewport/view.h"
#include "graphics/viewport/visibility.h"
}

namespace graphics::viewport {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Through a fisheye, ground lies where the angle of each pixel meets it, lit from above, and is missing past the sweep of the lens", "[gpu]") {
    constexpr float half_width = 1.6F;
    constexpr float widest = 0.8F;
    constexpr viewport_sun noon{.direction = {.x = 0, .y = 0, .z = 1}, .light = 1};
    const Scene scene;
    auto camera = scene.camera(shading_camera_projection_fisheye);
    camera.camera.lens.size = {2, 2};
    camera.camera.lens.sweep = 2 * widest;
    const viewport_terrain_view view{
        .suns = &noon,
        .terrain =
            {.camera = camera,
                .plane = {.origin = {.x = -half_width, .y = half_width, .z = -1}, .across = {.x = 1, .y = 0, .z = 0}, .up = {.x = 0, .y = 1, .z = 0}},
                .cell = {scene.pitch, scene.pitch},
                .rise = 1,
                .steps = viewport_terrain_most_steps,
                .identity = {.object = 1, .material = 2}},
        .exposure = {.camera = camera, .up = {.x = 0, .y = 0, .z = 1}, .reading = viewport_exposure_reading_received, .suns = 1, .rim = 1, .rays = 1, .lift = 0.001F, .reach = 100},
        .columns = scene.side,
        .rows = scene.side
    };
    const auto level = scene.even(viewport_terrain_role_heights, {0, 0, 0, 1});
    const auto lit = scene.stage.picture(viewport_terrain_plan, view, viewport_terrain_role_exposure, {level});
    scene.each_pixel(scene.stage.picture(viewport_terrain_plan, view, viewport_terrain_role_positions, {level}), [&](std::uint32_t x, std::uint32_t y, const std::array<float, 4>& texel) {
        const float across = scene.x(x) / half_width;
        const float up = scene.y(y) / half_width;
        const float angle = std::hypot(across, up);
        const float reach = std::tan(angle) / angle;
        CAPTURE(x, y, angle);
        const auto visible = Catch::Matchers::WithinAbs(angle < widest ? 1 : 0, 0);
        CHECK_THAT(texel[3], visible);
        CHECK_THAT(lit[(y * scene.side) + x][0], visible);
        CHECK((angle >= widest || (std::abs(texel[0] - (reach * across)) < 1e-3F && std::abs(texel[1] - (reach * up)) < 1e-3F)));
    });
}

}
