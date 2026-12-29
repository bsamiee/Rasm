#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <ranges>
#include <vector>

#include "graphics/scheduling/ordering.hxx"
#include "graphics/shading/fields/lowering.h"
#include "graphics/simulation/particles/forces.h"
#include "graphics/simulation/particles/solver.h"
#include "graphics/simulation/particles/sources.h"
#include "graphics/simulation/particles/state.h"
#include "metal/operation.hxx"

namespace {

using Catch::Matchers::WithinRel;
using test::metal::Operation_stage;
using test::metal::Supplied;

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr auto endless = std::numeric_limits<float>::infinity();
constexpr auto middle = 50.0F;
constexpr auto fall = 9.80665;

auto source_of(const simulation_particle_emission& emission, const simulation_particle_birth& birth) -> simulation_particle_shape_source {
    return {
        .shape = {.center = {.x = middle, .y = middle, .z = middle}, .extent = {.x = 1e-6F, .y = 1e-6F, .z = 1e-6F}, .turn = {0.0F, 0.0F, 0.0F, 1.0F}}, .emission = emission, .birth = birth, .even = 1U
    };
}

template <typename Record>
constexpr auto entry(std::uint32_t type, const Record& record) -> field_node {
    return {.type = type, .record = &record};
}

struct Trial {
    std::vector<field_node> sources;
    std::vector<field_node> forces;
    std::uint32_t capacity;
    simulation_particle_overflow overflow{simulation_particle_overflow_wait};
    Operation_stage stage{1U, 1U, SIMULATION_SHADERS};
    double time{};
    std::vector<Supplied> before{};

    auto step(double interval) -> void {
        const simulation_particle_design design{
            .medium = simulation_medium_air, .overflow = overflow, .sources = sources.data(), .source_count = sources.size(), .forces = forces.data(), .force_count = forces.size()
        };
        const simulation_particle_step stated{
            .design = &design,
            .domain =
                {.size = {.x = 2.0F * middle, .y = 2.0F * middle, .z = 2.0F * middle},
                    .lower = {simulation_side_open, simulation_side_open, simulation_side_open},
                    .upper = {simulation_side_open, simulation_side_open, simulation_side_open}},
            .capacity = capacity,
            .time = time,
            .interval = interval
        };
        const std::array next{
            Supplied{.role = simulation_particles_role_particles, .object = stage.buffer(std::vector<simulation_particle>(capacity))},
            Supplied{.role = simulation_particles_role_order, .object = stage.buffer(std::vector<std::byte>(graphics::scheduling::counts(capacity).bytes))},
            Supplied{.role = simulation_particles_role_store, .object = stage.buffer(std::vector<simulation_particle_store>(1U))},
            Supplied{.role = simulation_particles_role_homes, .object = stage.buffer(std::vector<simulation_particle_home>(capacity))}
        };
        stage.run(simulation_particles_plan, stated, next, before);
        before = {
            {.role = simulation_particles_role_before, .object = next[0].object},
            {.role = simulation_particles_role_order_before, .object = next[1].object},
            {.role = simulation_particles_role_store_before, .object = next[2].object},
            {.role = simulation_particles_role_homes_before, .object = next[3].object}
        };
        time += interval;
    }

    template <typename Item>
    auto held(simulation_particles_role role) const -> std::vector<Item> {
        const auto found = std::ranges::find(before, role, &Supplied::role);
        REQUIRE(found != before.end());
        return test::metal::buffer_span<const Item>(static_cast<id<MTLBuffer>>(found->object)) | std::ranges::to<std::vector>();
    }

    auto store() const -> simulation_particle_store { return held<simulation_particle_store>(simulation_particles_role_store_before).front(); }

    auto living() const -> std::vector<simulation_particle> {
        const auto particles = held<simulation_particle>(simulation_particles_role_before);
        const auto count = store().living;
        REQUIRE(count <= capacity);
        return held<std::uint32_t>(simulation_particles_role_order_before) | std::views::take(count) | std::views::transform([&particles](std::uint32_t place) {
            REQUIRE(place < particles.size());
            return particles[place];
        }) | std::ranges::to<std::vector>();
    }

    auto flown(double duration, std::uint32_t steps) -> std::vector<simulation_particle> {
        std::ranges::for_each(std::views::indices(steps), [&](std::uint32_t) { step(duration / steps); });
        return living();
    }
};

constexpr auto moved = entry(simulation_particle_force_move, simulation_particle_move_plain);
constexpr auto fallen = entry(simulation_particle_force_gravity, simulation_particle_gravity_earth);

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("a store with room left ends nothing, however many were born since", "[native][gpu][particles]") {
    @autoreleasepool {
        const auto kept = source_of({.burst = 1U, .length = endless}, {.life = endless, .radius = 1e-3F, .density = 1000.0F});
        const auto passing = source_of({.rate = 600.0F, .length = endless}, {.life = 0.1F, .radius = 1e-3F, .density = 1000.0F});
        Trial trial{
            .sources = {entry(simulation_particle_origin_shape, kept), entry(simulation_particle_origin_shape, passing)},
            .forces = {moved},
            .capacity = 100U,
            .overflow = simulation_particle_overflow_oldest
        };
        const auto living = trial.flown(1.0, 60U);
        REQUIRE_FALSE(living.empty());
        REQUIRE(living.size() < trial.capacity);
        REQUIRE(trial.store().number > 500U);
        CHECK(living.front().source == 0U);
    }
}

TEST_CASE("sand falls at the speed its drag balances", "[native][gpu][particles]") {
    @autoreleasepool {
        constexpr auto radius = 1e-4;
        constexpr auto density = 2650.0;
        const auto air = simulation_medium_air;
        const auto grain = source_of({.burst = 1U, .length = endless}, {.life = endless, .radius = static_cast<float>(radius), .density = static_cast<float>(density)});
        Trial trial{.sources = {entry(simulation_particle_origin_shape, grain)}, .forces = {fallen, entry(simulation_particle_force_air, simulation_particle_air_still), moved}, .capacity = 4U};
        const auto living = trial.flown(2.0, 100U);
        REQUIRE(living.size() == 1U);
        const auto speed = -double{living.front().velocity.y};
        const auto reynolds = 2.0 * double{air.density} * speed * radius / double{air.viscosity};
        CHECK_THAT(speed * (1.0 + 0.15 * std::pow(reynolds, 0.687)), WithinRel(2.0 * density * radius * radius * fall / (9.0 * double{air.viscosity}), 0.015));
    }
}

}
