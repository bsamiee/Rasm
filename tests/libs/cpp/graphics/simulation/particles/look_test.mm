#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <limits>
#include <vector>

#include "graphics/effects/particles/sprites.h"
#include "graphics/shading/fields/lowering.h"
#include "graphics/simulation/particles/look.h"
#include "graphics/simulation/particles/state.h"
#include "metal/operation.hpp"

namespace {

using Catch::Matchers::RangeEquals;
using Catch::Matchers::WithinRel;

// --- [FIXTURES] ------------------------------------------------------------------------

auto filmed(float radius, float moved, float panned) -> std::vector<std::array<float, 4>> {
    constexpr auto side = 64U;
    constexpr auto shutter = 0.1F;
    const test::metal::Operation_stage stage{side, side, SIMULATION_SHADERS};
    const auto seen_from = [](float x) static {
        return shading_camera_view{
            .camera = {
                .view_to_world = {{{1.0F, 0.0F, 0.0F, 0.0F}, {0.0F, 1.0F, 0.0F, 0.0F}, {0.0F, 0.0F, 1.0F, 0.0F}, {x, 5.0F, 9.0F, 1.0F}}},
                .lens = {.kind = shading_camera_projection_rectilinear, .width = side, .height = side, .size = {1.0F, 1.0F}}
            }
        };
    };
    const simulation_particle grain{
        .position = {5.0F, 5.0F, 5.0F},
        .radius = radius,
        .velocity = {moved / shutter, 0.0F, 0.0F},
        .age = 1.0F,
        .before = {5.0F - moved, 5.0F, 5.0F},
        .life = std::numeric_limits<float>::infinity(),
        .density = 1000.0F
    };
    const simulation_particle_look look{.light = {1.0F, 1.0F, 1.0F}, .size = 1.0F, .aspect = 1.0F, .shape = effect_sprite_shape_disc};
    const field_node shown{.record = &look};
    const simulation_particle_drawing drawing{
        .looks = &shown,
        .look_count = 1U,
        .capacity = 1U,
        .sight = {.domain = {.size = {10.0F, 10.0F, 10.0F}}, .view = seen_from(5.0F), .opened = seen_from(5.0F + panned), .shutter = shutter, .interval = shutter}
    };
    const auto store = stage.buffer(std::array{simulation_particle_store{.living = 1U, .number = 1U}});
    const auto sprites = stage.items<effect_sprite>(simulation_particle_sprites_plan,
        drawing,
        simulation_particle_sprites_role_sprites,
        1U,
        {{simulation_particle_sprites_role_particles, stage.buffer(std::array{grain})},
            {simulation_particle_sprites_role_homes, stage.buffer(std::array{simulation_particle_home{}})},
            {simulation_particle_sprites_role_order, stage.buffer(std::array{0U, 0U, 0U, 0U})},
            {simulation_particle_sprites_role_store, store}});
    auto painting = effect_sprites_standard;
    painting.capacity = 1U;
    painting.view = seen_from(5.0F);
    return stage.picture(effect_sprites_plan, painting, effect_sprites_role_picture, {{effect_sprites_role_sprites, stage.buffer(sprites)}, {effect_sprites_role_count, store}});
}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("a grain sends as much light through a pixel, a disc or a streak as its size gives", "[native][gpu][particles]") {
    @autoreleasepool {
        const auto lit = [](float radius, float moved) static {
            return std::ranges::fold_left(filmed(radius, moved, 0.0F), 0.0, [](double sum, const auto& pixel) static { return sum + double{pixel[0]}; }) / std::pow(double{radius}, 2.0);
        };
        const auto small = lit(0.01F, 0.0F);
        REQUIRE(small > 0.0);
        CHECK_THAT(lit(0.25F, 0.0F), WithinRel(small, 0.05));
        CHECK_THAT(lit(0.01F, 1.0F), WithinRel(small, 0.05));
        CHECK_THAT(lit(0.1F, 1.0F), WithinRel(small, 0.05));
    }
}

TEST_CASE("a grain streaks alike as it passes the camera or the camera passes it while the shutter is open", "[native][gpu][particles]") {
    @autoreleasepool {
        const auto passed = filmed(0.03F, 0.5F, 0.0F);
        CHECK(std::ranges::count_if(passed, [](const auto& pixel) static { return pixel[0] > 1e-3F; }) > 7);
        CHECK_THAT(filmed(0.03F, 0.0F, 0.5F), RangeEquals(passed, [](const auto& panned, const auto& moved) static { return std::abs(panned[0] - moved[0]) < 1e-3F; }));
    }
}

}
