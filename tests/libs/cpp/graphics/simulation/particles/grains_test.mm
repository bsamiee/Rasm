#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <ranges>

#include "../library.hpp"
#include "graphics/simulation/fluids/compositing.h"
#include "graphics/simulation/particles/system.h"

namespace {

using Catch::Matchers::WithinRel;
using test::metal::checked;
using test::simulation::ball;
using test::simulation::done;
using test::simulation::Library;
using test::simulation::made;

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(Library, "a grain sends as much light through a pixel, a disc or a streak as its size gives", "[native][gpu][simulation]") {
    constexpr auto side = 64UZ;
    const auto lit = [&](float diameter, float speed) {
        const particle_step step{
            .domain = {.size = {.x = 10.0F, .y = 10.0F, .z = 10.0F}, .lower = {}, .upper = {}},
            .material = {.density = 1000.0F, .heat_capacity = 1000.0F, .emissivity = 0.0F, .bounce = 0.0F, .grip = 0.0F},
            .birth = {.life = 100.0F, .life_spread = 0.0F, .diameter = diameter, .diameter_spread = 0.0F, .temperature = 1500.0F, .scatter = 0.0F},
            .interval = 0.1F,
            .seed = 1U,
        };
        simulation_fluid_source spark{};
        spark.shape = ball({.x = 5.0F, .y = 5.0F, .z = 5.0F}, 0.01F);
        spark.velocity = {.x = speed, .y = 0.0F, .z = 0.0F};
        const auto grain = made<simulation_particles, simulation_particles_destroy>([&](auto value, auto error) { return simulation_particles_create(held.get(), 1U, value, error); });
        std::ranges::for_each(std::array{1.0F, 0.0F},
            [&](float births) { done([&](void** error) { return simulation_particles_advance(grain.get(), &step, &spark, births, nullptr, nullptr, scheduling_pace_shared, error); }); });
        REQUIRE(simulation_particles_count_read(grain.get()) == 1U);
        const auto target = texture(side, side, MTLPixelFormatRGBA32Float);
        simulation_drawing drawing{};
        drawing.scene.view.camera.view_to_world = {{{1.0F, 0.0F, 0.0F, 0.0F}, {0.0F, 1.0F, 0.0F, 0.0F}, {0.0F, 0.0F, 1.0F, 0.0F}, {5.0F, 5.0F, 9.0F, 1.0F}}};
        drawing.scene.view.camera.lens.kind = shading_camera_projection_rectilinear;
        drawing.scene.view.camera.lens.width = side;
        drawing.scene.view.camera.lens.height = side;
        drawing.scene.view.camera.lens.size = {1.0F, 1.0F};
        drawing.scene.grains.emissivity = 1.0F;
        drawing.scene.grains.shutter = step.interval;
        drawing.particles = grain.get();
        drawing.target = target;
        done([&](void** error) { return simulation_draw(held.get(), &drawing, scheduling_pace_shared, error); });
        const auto pixels = checked(gpu.read_texture<std::array<float, 4>>(target));
        return std::ranges::fold_left(pixels, 0.0, [](double sum, const auto& pixel) static { return sum + static_cast<double>(pixel[0]); }) / std::pow(static_cast<double>(diameter), 2.0);
    };
    const auto small = lit(0.02F, 0.0F);
    REQUIRE(small > 0.0);
    CHECK_THAT(lit(0.5F, 0.0F), WithinRel(small, 0.05));
    CHECK_THAT(lit(0.02F, 10.0F), WithinRel(small, 0.05));
    CHECK_THAT(lit(0.2F, 10.0F), WithinRel(small, 0.05));
}

}
