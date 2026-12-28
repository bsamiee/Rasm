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
#include <ranges>
#include <span>
#include <vector>

#include "graphics/shading/fields/lowering.h"
#include "graphics/simulation/particles/forces.h"
#include "graphics/simulation/particles/solver.h"
#include "graphics/simulation/particles/sources.h"
#include "graphics/simulation/particles/state.h"
#include "metal/operation.hpp"

namespace {

using Catch::Matchers::WithinAbs;
using Catch::Matchers::WithinRel;
using test::metal::Operation_stage;

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr auto endless = std::numeric_limits<float>::infinity();
constexpr auto middle = 50.0F;

auto point_source(const simulation_particle_emission& emission, const simulation_particle_birth& birth) -> simulation_particle_shape_source {
    return {
        .shape = {.kind = simulation_shape_kind_solid, .center = {middle, middle, middle}, .extent = {1e-6F, 1e-6F, 1e-6F}, .turn = {0.0F, 0.0F, 0.0F, 1.0F}},
        .emission = emission,
        .birth = birth,
        .even = 1U
    };
}

template <typename Record>
auto entry(std::uint32_t type, const Record& record, std::span<const field_control> controls = {}) -> field_node {
    return {.type = type, .control_count = static_cast<std::uint32_t>(controls.size()), .record = &record, .controls = controls.data()};
}

struct Trial {
    std::vector<field_node> sources;
    std::vector<field_node> forces;
    std::uint32_t capacity;
    simulation_particle_overflow overflow{simulation_particle_overflow_wait};
    std::vector<field_node> fields{};
    Operation_stage stage{1U, 1U, SIMULATION_SHADERS};
    double time{};
    std::vector<simulation_particle> particles = std::vector<simulation_particle>(capacity);
    std::vector<std::uint32_t> order = std::vector<std::uint32_t>((capacity / 4U + 1U) * 4U);
    std::vector<simulation_particle_store> store = std::vector<simulation_particle_store>(1U);

    auto step(double interval) -> void {
        constexpr std::array open{simulation_side_open, simulation_side_open, simulation_side_open};
        simulation_particle_design design{
            .domain = {.size = {2.0F * middle, 2.0F * middle, 2.0F * middle}, .lower = {open[0], open[1], open[2]}, .upper = {open[0], open[1], open[2]}},
            .capacity = capacity,
            .medium = simulation_medium_air,
            .overflow = overflow,
            .fields = fields.data(),
            .field_count = fields.size(),
            .sources = sources.data(),
            .source_count = sources.size(),
            .forces = forces.data(),
            .force_count = forces.size()
        };
        const simulation_particle_step stated{.design = &design, .time = time, .interval = interval};
        const std::initializer_list<test::metal::Supplied> before{
            {simulation_particles_role_before, stage.buffer(particles)}, {simulation_particles_role_order_before, stage.buffer(order)}, {simulation_particles_role_store_before, stage.buffer(store)}
        };
        const auto next = stage.items<simulation_particle>(simulation_particles_plan, stated, simulation_particles_role_particles, particles.size(), before);
        const auto places = stage.items<std::uint32_t>(simulation_particles_plan, stated, simulation_particles_role_order, order.size(), before);
        store = stage.items<simulation_particle_store>(simulation_particles_plan, stated, simulation_particles_role_store, 1U, before);
        particles = next;
        order = places;
        time += interval;
    }

    auto living() const -> std::vector<simulation_particle> {
        return order | std::views::take(store.front().living) | std::views::transform([&](std::uint32_t place) { return particles.at(place); }) | std::ranges::to<std::vector>();
    }
};

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("a thrown particle flies its parabola in long steps and in short ones alike", "[native][gpu][particles]") {
    @autoreleasepool {
        const auto steps = GENERATE(1U, 4U, 40U);
        CAPTURE(steps);
        const auto thrown = point_source({.burst = 8U, .length = endless}, {.life = endless, .radius = 1e-3F, .velocity = {3.0F, 4.0F, 0.0F}, .temperature = 293.0F, .density = 1000.0F});
        Trial trial{
            .sources = {entry(simulation_particle_origin_shape, thrown)},
            .forces = {entry(simulation_particle_force_gravity, simulation_particle_gravity_earth), entry(simulation_particle_force_move, simulation_particle_move_plain)},
            .capacity = 64U
        };
        std::ranges::for_each(std::views::indices(steps), [&](std::uint32_t) { trial.step(2.0 / steps); });
        const auto living = trial.living();
        REQUIRE(living.size() == 8U);
        CHECK_THAT(living.front().position.x, WithinAbs(middle + 6.0, 1e-3));
        CHECK_THAT(living.front().position.y, WithinAbs(middle + 8.0 - (2.0 * 9.80665), 1e-3));
        CHECK_THAT(living.front().velocity.y, WithinAbs(4.0 - (2.0 * 9.80665), 1e-3));
        CHECK_THAT(living.front().age, WithinRel(2.0F, 1e-4F));
    }
}

TEST_CASE("a stream gives the births its rate asks for, each flown from its own moment", "[native][gpu][particles]") {
    @autoreleasepool {
        constexpr auto rate = 1000.0F;
        constexpr auto speed = 30.0F;
        const auto stream = point_source({.rate = rate, .length = endless}, {.life = endless, .radius = 1e-3F, .velocity = {speed, 0.0F, 0.0F}, .density = 1000.0F});
        Trial trial{.sources = {entry(simulation_particle_origin_shape, stream)}, .forces = {entry(simulation_particle_force_move, simulation_particle_move_plain)}, .capacity = 1200U};
        std::ranges::for_each(std::views::indices(24U), [&](std::uint32_t) { trial.step(1.0 / 24.0); });
        const auto living = trial.living();
        REQUIRE(living.size() == 1000U);
        const auto gap =
            std::ranges::max(living | std::views::adjacent_transform<2U>([](const auto& older, const auto& younger) { return std::abs(older.position.x - younger.position.x - speed / rate); }));
        CHECK_THAT(gap, WithinAbs(0.0, 1e-3));
        CHECK_THAT(living.back().age, WithinAbs(0.5 / rate, 1e-4));
    }
}

TEST_CASE("a full store lets births wait, drops them or ends the oldest, and never ends a living one otherwise", "[native][gpu][particles]") {
    @autoreleasepool {
        const auto overflow = GENERATE(simulation_particle_overflow_wait, simulation_particle_overflow_drop, simulation_particle_overflow_oldest);
        CAPTURE(overflow);
        const auto stream = point_source({.rate = 600.0F, .length = endless}, {.life = endless, .radius = 1e-3F, .density = 1000.0F});
        Trial trial{
            .sources = {entry(simulation_particle_origin_shape, stream)}, .forces = {entry(simulation_particle_force_move, simulation_particle_move_plain)}, .capacity = 100U, .overflow = overflow
        };
        std::ranges::for_each(std::views::indices(30U), [&](std::uint32_t) { trial.step(1.0 / 60.0); });
        const auto living = trial.living();
        const bool renewed = overflow == simulation_particle_overflow_oldest;
        REQUIRE(living.size() == 100U);
        CHECK(std::ranges::is_sorted(living, std::ranges::less{}, &simulation_particle::number));
        CHECK(living.front().number == (renewed ? 200U : 0U));
        CHECK(trial.store.front().number == (renewed ? 300U : 100U));
        CHECK(std::span{trial.store.front().waiting}.front() == (overflow == simulation_particle_overflow_wait ? 200U : 0U));
    }
}

TEST_CASE("a control follows a reading of the particle, at its birth and in its flight", "[native][gpu][particles]") {
    @autoreleasepool {
        const auto still = point_source({.burst = 1000U, .length = endless}, {.life = endless, .radius = 1e-3F, .density = 1000.0F});
        const simulation_particle_reading draw{.quantity = simulation_particle_quantity_draw, .seed = 5U};
        const simulation_particle_reading age{.quantity = simulation_particle_quantity_age};
        const std::array widths{field_knot{.at = 0.0F, .value = {1e-3F}}, field_knot{.at = 1.0F, .value = {3e-3F}}};
        const std::array ends{field_knot{.at = 0.25F, .value = {0.0F}}, field_knot{.at = 0.25F, .value = {1.0F}}};
        const auto following = [](std::uint32_t field, std::size_t offset, std::span<const field_knot> knots, field_blend blend) {
            return std::array{field_control{
                .response = {.knots = {.first = knots.data(), .count = static_cast<std::uint32_t>(knots.size())}, .blend = blend},
                .field = field,
                .lane = field_lane_x,
                .offset = static_cast<std::uint32_t>(offset),
                .lanes = 1U,
                .scalar = parameter_scalar_float32
            }};
        };
        const auto spread = following(1U, offsetof(simulation_particle_shape_source, birth) + offsetof(simulation_particle_birth, radius), widths, field_blend_linear);
        const auto ending = following(2U, offsetof(simulation_particle_end, when), ends, field_blend_step);
        const simulation_particle_end end{};
        Trial trial{
            .sources = {entry(simulation_particle_origin_shape, still, spread)},
            .forces = {entry(simulation_particle_force_end, end, ending)},
            .capacity = 1000U,
            .fields = {entry(simulation_field_kind_particle, draw), entry(simulation_field_kind_particle, age)}
        };
        trial.step(0.1);
        const auto [thinnest, widest] = std::ranges::minmax(trial.living() | std::views::transform(&simulation_particle::radius) | std::ranges::to<std::vector>());
        CHECK_THAT(thinnest, WithinAbs(1e-3, 2e-5));
        CHECK_THAT(widest, WithinAbs(3e-3, 2e-5));
        trial.step(0.1);
        CHECK(trial.living().size() == 1000U);
        trial.step(0.2);
        trial.step(0.1);
        CHECK(trial.living().empty());
    }
}

TEST_CASE("a grain of char goes dark at once without fuel and glows for seconds with it", "[native][gpu][particles]") {
    struct Ember {
        float width;
        float wind;
        double dark;
        double lasts;
    };

    @autoreleasepool {
        const auto ember = GENERATE(Ember{.width = 1e-3F, .wind = 0.5F, .dark = 0.13, .lasts = 5.0}, Ember{.width = 1e-3F, .wind = 3.0F, .dark = 0.09, .lasts = 3.0});
        CAPTURE(ember.width, ember.wind);
        const auto grain = point_source({.burst = 1U, .length = endless}, {.life = endless, .radius = 0.5F * ember.width, .temperature = 1300.0F, .density = 299.9F});
        const simulation_particle_limit held{};
        const simulation_particle_air passing{.wind = {ember.wind, 0.0F, 0.0F}, .strength = 1.0F};
        const auto darkened = [&](bool burns, double interval) {
            std::vector forces{entry(simulation_particle_force_limit, held), entry(simulation_particle_force_air, passing)};
            forces.append_range(std::views::repeat(entry(simulation_particle_force_burning, simulation_particle_burning_char), burns ? 1 : 0));
            forces.push_back(entry(simulation_particle_force_heat, simulation_particle_heat_char));
            Trial trial{.sources = {entry(simulation_particle_origin_shape, grain)}, .forces = forces, .capacity = 4U};
            std::ranges::find_if(std::views::indices(200U), [&](std::uint32_t) {
                trial.step(interval);
                return trial.living().front().temperature < 900.0F;
            });
            return trial.time;
        };
        CHECK_THAT(darkened(false, 0.005), WithinRel(ember.dark, 0.25));
        const auto lasted = darkened(true, 0.05);
        CHECK(lasted > 0.5 * ember.lasts);
        CHECK(lasted < 2.0 * ember.lasts);
    }
}

}
