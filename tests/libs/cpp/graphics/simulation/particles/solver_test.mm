#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <ranges>
#include <span>
#include <vector>

#include "graphics/scheduling/ordering.hxx"
#include "graphics/shading/fields/lowering.h"
#include "graphics/simulation/particles/forces.h"
#include "graphics/simulation/particles/solver.h"
#include "graphics/simulation/particles/sources.h"
#include "graphics/simulation/particles/state.h"
#include "metal/bindings.hxx"
#include "metal/buffer.hxx"
#include "metal/operation.hxx"

namespace {

using test::metal::buffer_span;
using test::metal::Supplied;
using test::metal::supplied;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto endless = std::numeric_limits<float>::infinity();
constexpr auto fall = 9.80665;
constexpr auto middle = 50.0F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Trial {
    std::vector<simulation_particle_shape_source> sources;
    std::vector<field_node> forces;
    std::uint32_t capacity;
    double duration;
    std::uint32_t steps;
    simulation_particle_overflow overflow{simulation_particle_overflow_wait};
};

struct Flown {
    std::vector<simulation_particle> living;
    simulation_particle_store store;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Record>
constexpr auto entry(std::uint32_t type, const Record& record) -> field_node {
    return {.type = type, .record = &record};
}

constexpr auto moved = entry(simulation_particle_force_move, simulation_particle_move_plain);

// --- [FIXTURES] ------------------------------------------------------------------------

auto source_of(const simulation_particle_emission& emission, const simulation_particle_birth& birth) -> simulation_particle_shape_source {
    return {
        .shape = {.center = {.x = middle, .y = middle, .z = middle}, .extent = {.x = 1e-6F, .y = 1e-6F, .z = 1e-6F}, .turn = {0.0F, 0.0F, 0.0F, 1.0F}}, .emission = emission, .birth = birth, .even = 1U
    };
}

auto flown(const Trial& trial) -> Flown {
    @autoreleasepool {
        const test::metal::Operation_stage stage{1U, 1U, SIMULATION_SHADERS};
        const auto origins = trial.sources
                             | std::views::transform([](const simulation_particle_shape_source& source) static { return entry(simulation_particle_origin_shape, source); })
                             | std::ranges::to<std::vector>();
        const simulation_particle_design design{
            .medium = simulation_medium_air, .overflow = trial.overflow, .sources = origins.data(), .source_count = origins.size(), .forces = trial.forces.data(), .force_count = trial.forces.size()
        };
        const simulation_domain domain{
            .size = {.x = 2.0F * middle, .y = 2.0F * middle, .z = 2.0F * middle},
            .lower = {simulation_side_open, simulation_side_open, simulation_side_open},
            .upper = {simulation_side_open, simulation_side_open, simulation_side_open}
        };
        const auto allocate = [&] {
            return std::array{
                stage.buffer<simulation_particle>(trial.capacity),
                stage.buffer<std::byte>(graphics::scheduling::counts(trial.capacity).bytes),
                stage.buffer<simulation_particle_store>(1UZ),
                stage.buffer<simulation_particle_home>(trial.capacity)
            };
        };
        const std::array banks{allocate(), allocate()};
        const auto outputs = [](const auto& bank) static {
            const auto& [particles, order, store, homes] = bank;
            return supplied(simulation_particles_role_particles, std::array{particles, homes, order, store});
        };
        const std::array next{outputs(banks.front()), outputs(banks.back())};
        const std::array inputs{supplied(simulation_particles_role_before, banks.front()), supplied(simulation_particles_role_before, banks.back())};
        const auto interval = trial.duration / trial.steps;
        std::ranges::for_each(std::views::indices(trial.steps), [&](std::uint32_t at) {
            @autoreleasepool {
                const simulation_particle_step stated{.design = &design, .domain = domain, .capacity = trial.capacity, .time = at * interval, .interval = interval};
                stage.run(simulation_particles_plan, stated, next[at % next.size()], at == 0U ? std::span<const Supplied>{} : std::span<const Supplied>{inputs[(at - 1U) % inputs.size()]});
            }
        });
        const auto& [particles_buffer, order_buffer, store_buffer, _] = banks[(trial.steps - 1U) % banks.size()];
        const auto stores = buffer_span<const simulation_particle_store>(store_buffer);
        REQUIRE_FALSE(stores.empty());
        const auto stored = stores.front();
        const auto particles = buffer_span<const simulation_particle>(particles_buffer);
        const auto order = buffer_span<const std::uint32_t>(order_buffer);
        REQUIRE(stored.living <= std::min<std::size_t>(trial.capacity, order.size()));
        return {
            .living = order.first(stored.living) | std::views::transform([particles](std::uint32_t place) {
                REQUIRE(place < particles.size());
                return particles[place];
            }) | std::ranges::to<std::vector>(),
            .store = stored
        };
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("a store with room left ends nothing, however many were born since", "[native][gpu][particles]") {
    constexpr auto capacity = 100U;
    const auto [living, store] = flown(
        {.sources =
                {source_of({.burst = 1U, .length = endless}, {.life = endless, .radius = 1e-3F, .density = 1000.0F}),
                    source_of({.rate = 600.0F, .length = endless}, {.life = 0.1F, .radius = 1e-3F, .density = 1000.0F})},
            .forces = {moved},
            .capacity = capacity,
            .duration = 1.0,
            .steps = 60U,
            .overflow = simulation_particle_overflow_oldest});
    REQUIRE_FALSE(living.empty());
    REQUIRE(living.size() < capacity);
    REQUIRE(store.number > 500U);
    CHECK(living.front().source == 0U);
}

TEST_CASE("sand falls at the speed its drag balances", "[native][gpu][particles]") {
    constexpr auto radius = 1e-4;
    constexpr auto density = 2650.0;
    const auto air = simulation_medium_air;
    const auto living = flown({.sources = {source_of({.burst = 1U, .length = endless}, {.life = endless, .radius = static_cast<float>(radius), .density = static_cast<float>(density)})},
                                  .forces = {entry(simulation_particle_force_gravity, simulation_particle_gravity_earth), entry(simulation_particle_force_air, simulation_particle_air_still), moved},
                                  .capacity = 4U,
                                  .duration = 2.0,
                                  .steps = 100U})
                            .living;
    REQUIRE(living.size() == 1U);
    const auto speed = -double{living.front().velocity.y};
    const auto reynolds = 2.0 * double{air.density} * speed * radius / double{air.viscosity};
    CHECK_THAT(speed * (1.0 + 0.15 * std::pow(reynolds, 0.687)), Catch::Matchers::WithinRel(2.0 * density * radius * radius * fall / (9.0 * double{air.viscosity}), 0.015));
}

}
