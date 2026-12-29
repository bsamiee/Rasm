#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <limits>
#include <ranges>

#include "graphics/effects/particles/sprites.h"
#include "graphics/imaging/camera/lens.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/fields/lowering.h"
#include "graphics/simulation/particles/look.h"
#include "graphics/simulation/particles/state.h"
#include "metal/operation.hxx"

namespace {

using Catch::Matchers::WithinRel;
using test::metal::Operation_stage;
using test::metal::Supplied;

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("a grain sends as much light through a pixel, a disc or a streak as its size gives", "[native][gpu][particles]") {
    constexpr auto side = 64U;
    constexpr auto shutter = 0.1F;
    constexpr auto samples = 4U;
    constexpr shading_camera_pose camera{
        .view_to_world = {.rows = {{1.0F, 0.0F, 0.0F, 0.0F}, {0.0F, 1.0F, 0.0F, 0.0F}, {0.0F, 0.0F, 1.0F, 0.0F}, {5.0F, 5.0F, 9.0F, 1.0F}}},
        .lens = {.kind = shading_camera_projection_rectilinear, .width = side, .height = side, .size = {1.0F, 1.0F}}
    };
    constexpr simulation_particle_look look{.light = {.x = 1.0F, .y = 1.0F, .z = 1.0F}, .size = 1.0F, .aspect = 1.0F, .shape = effect_sprite_shape_disc};
    const field_node shown{.record = &look};
    const simulation_particle_drawing base_drawing{
        .looks = &shown, .look_count = 1U, .capacity = 1U, .sight = {.domain = {.size = {.x = 10.0F, .y = 10.0F, .z = 10.0F}}, .shutter = shutter, .interval = shutter}
    };
    auto base_painting = effect_sprites_standard;
    base_painting.capacity = 1U;
    base_painting.bokeh = {.iris = {.blades = 6, .squeeze = 1.0F}, .rim = 0.5F, .rim_width = 0.25F};
    @autoreleasepool {
        const Operation_stage stage{side, side, SIMULATION_SHADERS};
        const auto store = stage.buffer(std::array{simulation_particle_store{.living = 1U, .number = 1U}});
        const auto homes = stage.buffer(std::array{simulation_particle_home{}});
        const auto order = stage.buffer(std::array{0U, 0U, 0U, 0U});
        const auto average = [&](float radius, float moved, float distance = 0.0F) {
            const simulation_particle grain{
                .position = {.x = 5.0F, .y = 5.0F, .z = 5.0F},
                .radius = radius,
                .velocity = {.x = moved / shutter},
                .age = 1.0F,
                .before = {.x = 5.0F - moved, .y = 5.0F, .z = 5.0F},
                .life = std::numeric_limits<float>::infinity(),
                .density = 1000.0F
            };
            const std::array sprite_inputs{
                Supplied{.role = simulation_particle_sprites_role_particles, .object = stage.buffer(std::array{grain})},
                Supplied{.role = simulation_particle_sprites_role_homes, .object = homes},
                Supplied{.role = simulation_particle_sprites_role_order, .object = order},
                Supplied{.role = simulation_particle_sprites_role_store, .object = store}
            };
            auto focused = base_painting;
            focused.focus = distance > 0.0F ? imaging_lens_focus{.focal_length = 0.2F, .f_number = 2.0F, .sensor_height = 0.024F, .distance = distance} : imaging_lens_focus{};
            const auto offset = [](unsigned at) static { return (static_cast<float>(at) + 0.5F) / samples - 0.5F; };
            const auto total = std::ranges::fold_left(std::views::indices(samples * samples), 0.0, [&](double sum, unsigned at) {
                @autoreleasepool {
                    const shading_camera_view view{.camera = camera, .jitter = packed_float2{offset(at % samples), offset(at / samples)}};
                    auto drawing = base_drawing;
                    drawing.sight.view = view;
                    drawing.sight.opened = view;
                    const auto sprites = stage.buffer(std::array{effect_sprite{}});
                    stage.run(simulation_particle_sprites_plan, drawing, {.role = simulation_particle_sprites_role_sprites, .object = sprites}, sprite_inputs);
                    auto painting = focused;
                    painting.view = view;
                    const auto picture = stage.picture(
                        effect_sprites_plan, painting, effect_sprites_role_picture, {{.role = effect_sprites_role_sprites, .object = sprites}, {.role = effect_sprites_role_count, .object = store}});
                    return std::ranges::fold_left(picture, sum, [](double held, const auto& pixel) static { return held + double{pixel[0]}; });
                }
            });
            return total / (double{radius} * double{radius} * double{samples * samples});
        };
        const auto small = average(0.01F, 0.0F);
        REQUIRE(small > 0.0);
        CHECK_THAT(average(0.01F, 0.0F, 4.0F), WithinRel(small, 0.05));
        CHECK_THAT(average(0.01F, 0.0F, 1.0F), WithinRel(small, 0.05));
        CHECK_THAT(average(0.25F, 0.0F), WithinRel(small, 0.05));
        CHECK_THAT(average(0.01F, 1.0F), WithinRel(small, 0.05));
        CHECK_THAT(average(0.1F, 1.0F), WithinRel(small, 0.05));
    }
}

}
