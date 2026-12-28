#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <numeric>
#include <ranges>

#include "../library.hpp"
#include "graphics/simulation/particles/system.h"

namespace {

using Catch::Matchers::WithinRel;
using test::simulation::ball;
using test::simulation::done;
using test::simulation::Library;
using test::simulation::made;

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(Library, "sand falls at the speed its drag balances", "[native][gpu][simulation]") {
    constexpr auto grains = 256U;
    constexpr particle_step step{
        .domain = {.size = {.x = 2.0F, .y = 20.0F, .z = 2.0F}, .lower = {}, .upper = {}},
        .material = {.density = 2650.0F, .heat_capacity = 800.0F, .emissivity = 0.0F, .bounce = 0.0F, .grip = 0.0F},
        .birth = {.life = 100.0F, .life_spread = 0.0F, .diameter = 2e-4F, .diameter_spread = 0.0F, .temperature = 293.0F, .scatter = 0.0F},
        .gravity = {.x = 0.0F, .y = -9.81F, .z = 0.0F},
        .wind = {},
        .air_density = 1.2F,
        .air_viscosity = 1.81e-5F,
        .air_temperature = 293.0F,
        .time = 0.0F,
        .interval = 0.01F,
        .seed = 4U,
    };
    const auto balance = std::ranges::fold_left(std::views::indices(64), 1.0F, [&](float speed, int) {
        const auto reynolds = step.air_density * speed * step.birth.diameter / step.air_viscosity;
        const auto free = (step.material.density) * step.birth.diameter * step.birth.diameter * 9.81F / (18.0F * step.air_viscosity);
        return std::midpoint(speed, free / (1.0F + 0.15F * std::pow(reynolds, 0.687F)));
    });
    simulation_fluid_source hopper{};
    hopper.shape = ball({.x = 1.0F, .y = 19.0F, .z = 1.0F}, 0.2F);
    const auto particles = made<simulation_particles, simulation_particles_destroy>([&](auto value, auto error) { return simulation_particles_create(held.get(), grains, value, error); });
    std::ranges::for_each(std::views::indices(200U), [&](std::uint32_t at) {
        particle_step placed = step;
        placed.time = float(at) * step.interval;
        done([&](void** error) { return simulation_particles_advance(particles.get(), &placed, &hopper, at == 0U ? float{grains} : 0.0F, nullptr, nullptr, scheduling_pace_shared, error); });
    });
    REQUIRE(simulation_particles_count_read(particles.get()) == grains);
    const auto falling = test::metal::buffer_span<const particle>((__bridge id<MTLBuffer>)simulation_particles_buffer_read(particles.get()));
    CHECK_THAT(-falling.front().velocity.y, WithinRel(balance, 0.03F));
}

}
