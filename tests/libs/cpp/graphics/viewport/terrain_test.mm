#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <cmath>

#include "graphics/shading/camera.h"
#include "graphics/viewport/plans.h"
#include "graphics/viewport/terrain.h"
#include "graphics/viewport/visibility.h"
#include "scene.hxx"

namespace graphics::viewport {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Through a fisheye, ground lies where the angle of each pixel meets it, lit from above, and is missing past the sweep of the lens", "[gpu]") {
    constexpr float widest = 0.8F;
    constexpr viewport_sun noon{.direction = {.x = 0, .y = 0, .z = 1}, .light = 1};
    const Scene scene;
    const float half_width = scene.span() / 2;
    auto camera = scene.camera(shading_camera_projection_fisheye);
    camera.camera.lens.size = {2, 2};
    camera.camera.lens.sweep = 2 * widest;
    const viewport_terrain_view view{
        .suns = &noon,
        .terrain =
            {.camera = camera,
                .plane = facing_plane({.x = -half_width, .y = half_width, .z = -1}),
                .cell = {scene.pitch, scene.pitch},
                .rise = 1,
                .steps = viewport_terrain_most_steps,
                .identity = {.object = 1, .material = 2}},
        .exposure = {.camera = camera, .up = noon.direction, .reading = viewport_exposure_reading_received, .suns = 1, .rim = 1, .rays = 1, .lift = 0.001F, .reach = 100},
        .columns = scene.size.width,
        .rows = scene.size.height
    };
    const auto heights = scene.even(viewport_terrain_role_heights, {0, 0, 0, 1});
    const auto read = [&](viewport_terrain_role role) { return scene.picture(viewport_terrain_plan, view, role, {heights}); };
    const auto lit = read(viewport_terrain_role_exposure);
    scene.each_pixel(
        [half_width](float x, float y, const auto& place, const auto& shone) {
            const float across = x / half_width;
            const float up = y / half_width;
            const float angle = std::hypot(across, up);
            const float reach = std::tan(angle) / angle;
            CAPTURE(angle);
            const auto visible = Catch::Matchers::WithinAbs(angle < widest ? 1 : 0, 0);
            CHECK_THAT(place[3], visible);
            CHECK_THAT(shone[0], visible);
            CHECK((angle >= widest || (std::abs(place[0] - (reach * across)) < 1e-3F && std::abs(place[1] - (reach * up)) < 1e-3F)));
        },
        read(viewport_terrain_role_positions),
        lit);
}

}
