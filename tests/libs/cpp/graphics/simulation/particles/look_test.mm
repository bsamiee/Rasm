#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <initializer_list>
#include <limits>
#include <numeric>
#include <vector>

#include "graphics/effects/particles/sprites.h"
#include "graphics/shading/fields/lowering.h"
#include "graphics/simulation/particles/look.h"
#include "graphics/simulation/particles/state.h"
#include "metal/operation.hpp"

namespace {

using Catch::Matchers::WithinRel;
using test::metal::Operation_stage;

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr auto side = 64U;

auto ahead_of(float distance) -> shading_camera_view {
    return {
        .camera = {
            .view_to_world = {{{1.0F, 0.0F, 0.0F, 0.0F}, {0.0F, 1.0F, 0.0F, 0.0F}, {0.0F, 0.0F, 1.0F, 0.0F}, {5.0F, 5.0F, 5.0F + distance, 1.0F}}},
            .lens = {.kind = shading_camera_projection_rectilinear, .width = side, .height = side, .size = {1.0F, 1.0F}}
        }
    };
}

auto drawn(const simulation_particle& grain, const simulation_particle_look& look, const shading_camera_view& closed, const shading_camera_view& opened, float shutter)
    -> std::vector<std::array<float, 4>> {
    const Operation_stage stage{side, side, SIMULATION_SHADERS};
    const field_node shown{.record = &look};
    const simulation_particle_drawing drawing{
        .looks = &shown, .look_count = 1U, .capacity = 1U, .sight = {.domain = {.size = {10.0F, 10.0F, 10.0F}}, .view = closed, .opened = opened, .shutter = shutter, .interval = 0.1F}
    };
    const auto store = stage.buffer(std::array{simulation_particle_store{.living = 1U, .number = 1U}});
    const auto sprites = stage.items<effect_sprite>(simulation_particle_sprites_plan,
        drawing,
        simulation_particle_sprites_role_sprites,
        1U,
        {{simulation_particle_sprites_role_particles, stage.buffer(std::array{grain})},
            {simulation_particle_sprites_role_order, stage.buffer(std::array{0U, 0U, 0U, 0U})},
            {simulation_particle_sprites_role_store, store}});
    auto painting = effect_sprites_standard;
    painting.capacity = 1U;
    painting.view = closed;
    return stage.picture(effect_sprites_plan, painting, effect_sprites_role_picture, {{effect_sprites_role_sprites, stage.buffer(sprites)}, {effect_sprites_role_count, store}});
}

auto light_of(const std::vector<std::array<float, 4>>& picture) -> double {
    return std::ranges::fold_left(picture, 0.0, [](double sum, const auto& pixel) static { return sum + static_cast<double>(pixel[0]); });
}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("a grain sends as much light through a pixel, a disc or a streak as its size gives", "[native][gpu][particles]") {
    @autoreleasepool {
        const auto lit = [](float radius, float speed) {
            const simulation_particle grain{
                .position = {5.0F, 5.0F, 5.0F},
                .radius = radius,
                .velocity = {speed, 0.0F, 0.0F},
                .age = 1.0F,
                .before = {5.0F - 0.1F * speed, 5.0F, 5.0F},
                .life = std::numeric_limits<float>::infinity(),
                .density = 1000.0F
            };
            const simulation_particle_look look{.light = {1.0F, 1.0F, 1.0F}, .size = 1.0F, .aspect = 1.0F, .shape = effect_sprite_shape_disc};
            return light_of(drawn(grain, look, ahead_of(4.0F), ahead_of(4.0F), 0.1F)) / std::pow(static_cast<double>(radius), 2.0);
        };
        const auto small = lit(0.01F, 0.0F);
        REQUIRE(small > 0.0);
        CHECK_THAT(lit(0.25F, 0.0F), WithinRel(small, 0.05));
        CHECK_THAT(lit(0.01F, 10.0F), WithinRel(small, 0.05));
        CHECK_THAT(lit(0.1F, 10.0F), WithinRel(small, 0.05));
    }
}

TEST_CASE("a grain at rest streaks as the camera moves while the shutter is open", "[native][gpu][particles]") {
    @autoreleasepool {
        const simulation_particle grain{.position = {5.0F, 5.0F, 5.0F}, .radius = 0.03F, .age = 1.0F, .before = {5.0F, 5.0F, 5.0F}, .life = std::numeric_limits<float>::infinity(), .density = 1000.0F};
        const simulation_particle_look look{.light = {1.0F, 1.0F, 1.0F}, .size = 1.0F, .aspect = 1.0F, .shape = effect_sprite_shape_disc};
        const auto closed = ahead_of(4.0F);
        auto opened = closed;
        opened.camera.view_to_world.rows[3].x -= 0.5F;
        const auto reached = [&](const shading_camera_view& before) {
            const auto picture = drawn(grain, look, closed, before, 0.1F);
            const auto lit = std::views::enumerate(picture)
                             | std::views::filter([](const auto& texel) static { return std::get<1>(texel)[0] > 1e-3F; })
                             | std::views::transform([](const auto& texel) static { return std::get<0>(texel) % side; })
                             | std::ranges::to<std::vector>();
            const auto [first, last] = std::ranges::minmax(lit);
            return last - first;
        };
        CHECK(reached(closed) <= 3);
        CHECK(reached(opened) >= 7);
    }
}

}
