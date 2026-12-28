#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <limits>
#include <numbers>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "graphics/shading/fields/lowering.h"
#include "graphics/simulation/particles/forces.h"
#include "graphics/simulation/particles/solver.h"
#include "graphics/simulation/particles/sources.h"
#include "graphics/simulation/particles/state.h"
#include "metal/operation.hpp"

namespace {

using Catch::Matchers::RangeEquals;
using Catch::Matchers::WithinAbs;
using Catch::Matchers::WithinRel;
using test::metal::Operation_stage;
using test::metal::Supplied;

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr auto endless = std::numeric_limits<float>::infinity();
constexpr auto middle = 50.0F;
constexpr auto fall = 9.80665;

auto source_of(const simulation_particle_emission& emission, const simulation_particle_birth& birth, packed_float3 extent = {1e-6F, 1e-6F, 1e-6F}) -> simulation_particle_shape_source {
    return {.shape = {.center = {middle, middle, middle}, .extent = extent, .turn = {0.0F, 0.0F, 0.0F, 1.0F}}, .emission = emission, .birth = birth, .even = 1U};
}

template <typename Record>
constexpr auto entry(std::uint32_t type, const Record& record, std::span<const field_control> controls = {}) -> field_node {
    return {.type = type, .control_count = static_cast<std::uint32_t>(controls.size()), .record = &record, .controls = controls.data()};
}

struct Trial {
    std::vector<field_node> sources;
    std::vector<field_node> forces;
    std::uint32_t capacity;
    simulation_particle_overflow overflow{simulation_particle_overflow_wait};
    std::vector<field_node> fields{};
    std::uint32_t flat{};
    Operation_stage stage{1U, 1U, SIMULATION_SHADERS};
    double time{};
    std::vector<Supplied> before{};

    auto step(double interval) -> void {
        const simulation_particle_design design{
            .medium = simulation_medium_air,
            .overflow = overflow,
            .flat = flat,
            .fields = fields.data(),
            .field_count = fields.size(),
            .sources = sources.data(),
            .source_count = sources.size(),
            .forces = forces.data(),
            .force_count = forces.size()
        };
        const simulation_particle_step stated{
            .design = &design,
            .domain =
                {.size = {2.0F * middle, 2.0F * middle, 2.0F * middle},
                    .lower = {simulation_side_open, simulation_side_open, simulation_side_open},
                    .upper = {simulation_side_open, simulation_side_open, simulation_side_open}},
            .capacity = capacity,
            .time = time,
            .interval = interval
        };
        const std::array next{
            Supplied{.role = simulation_particles_role_particles, .object = stage.buffer(std::vector<simulation_particle>(capacity))},
            Supplied{.role = simulation_particles_role_homes, .object = stage.buffer(std::vector<simulation_particle_home>(capacity))},
            Supplied{.role = simulation_particles_role_order, .object = stage.buffer(std::vector<std::uint32_t>((capacity / 4U + 1U) * 4U))},
            Supplied{.role = simulation_particles_role_store, .object = stage.buffer(std::vector<simulation_particle_store>(1U))}
        };
        stage.run(simulation_particles_plan, stated, next, before);
        before = {
            {.role = simulation_particles_role_before, .object = next[0].object},
            {.role = simulation_particles_role_homes_before, .object = next[1].object},
            {.role = simulation_particles_role_order_before, .object = next[2].object},
            {.role = simulation_particles_role_store_before, .object = next[3].object}
        };
        time += interval;
    }

    template <typename Item>
    auto held(simulation_particles_role role) const -> std::vector<Item> {
        const auto found = std::ranges::find(before, std::uint32_t{role}, &Supplied::role);
        return test::metal::buffer_span<const Item>(static_cast<id<MTLBuffer>>(found->object)) | std::ranges::to<std::vector>();
    }

    auto store() const -> simulation_particle_store { return held<simulation_particle_store>(simulation_particles_role_store_before).front(); }

    template <typename Item = simulation_particle>
    auto living(simulation_particles_role role = simulation_particles_role_before) const -> std::vector<Item> {
        const auto items = held<Item>(role);
        return held<std::uint32_t>(simulation_particles_role_order_before) | std::views::take(store().living) | std::views::transform([&items](std::uint32_t place) {
            return items.at(place);
        }) | std::ranges::to<std::vector>();
    }

    auto flown(double duration, std::uint32_t steps) -> std::vector<simulation_particle> {
        std::ranges::for_each(std::views::indices(steps), [&](std::uint32_t) { step(duration / steps); });
        return living();
    }
};

auto following(std::uint32_t field, std::size_t offset, std::span<const field_knot> knots, field_blend blend, field_lane lane = field_lane_x) -> field_control {
    return {
        .response = {.knots = {.first = knots.data(), .count = static_cast<std::uint32_t>(knots.size())}, .blend = blend},
        .field = field,
        .lane = lane,
        .offset = static_cast<std::uint32_t>(offset),
        .lanes = 1U,
        .scalar = parameter_scalar_float32
    };
}

constexpr auto moved = entry(simulation_particle_force_move, simulation_particle_move_plain);
constexpr auto fallen = entry(simulation_particle_force_gravity, simulation_particle_gravity_earth);

// --- [TESTS] ---------------------------------------------------------------------------

// --- [BIRTHS]

TEST_CASE("births come at the moments a rate, its pulses and a burst state and fly from there, in one long step or short ones", "[native][gpu][particles]") {
    @autoreleasepool {
        constexpr auto speed = 30.0F;
        constexpr std::array births{0.05, 0.15, 0.75, 0.85};
        const auto steps = GENERATE(1U, 7U);
        const auto moment = GENERATE(0.16, 0.69, 0.83);
        CAPTURE(steps, moment);
        const auto pulses = source_of({.rate = 10.0F, .length = endless, .on = 0.2F, .off = 0.5F}, {.life = endless, .radius = 1e-3F, .velocity = {speed, 0.0F, 0.0F}, .density = 1000.0F});
        const auto burst = source_of({.burst = 5U, .start = 0.1F, .length = 1.0F}, {.life = endless, .radius = 1e-3F, .density = 1000.0F});
        Trial trial{.sources = {entry(simulation_particle_origin_shape, pulses), entry(simulation_particle_origin_shape, burst)}, .forces = {moved}, .capacity = 64U};
        const auto living = trial.flown(moment, steps);
        const auto of_source = [&](std::uint16_t source, auto measure) {
            return living | std::views::filter([source](const simulation_particle& born) { return born.source == source; }) | std::views::transform(measure) | std::ranges::to<std::vector>();
        };
        const auto ages =
            births | std::views::filter([&](double birth) { return birth < moment; }) | std::views::transform([&](double birth) { return moment - birth; }) | std::ranges::to<std::vector>();
        const auto close = [](double found, double stated) static { return std::abs(found - stated) < 1e-3; };
        CHECK_THAT(of_source(0U, &simulation_particle::age), RangeEquals(ages, close));
        CHECK_THAT(of_source(0U, [](const simulation_particle& born) static { return double{born.position.x - middle} / double{speed}; }), RangeEquals(ages, close));
        CHECK_THAT(of_source(1U, &simulation_particle::age), RangeEquals(std::vector(5UZ, moment - 0.1), close));
    }
}

TEST_CASE("a full store lets births wait, drops them or ends the oldest, and never ends a living one otherwise", "[native][gpu][particles]") {
    @autoreleasepool {
        const auto overflow = GENERATE(simulation_particle_overflow_wait, simulation_particle_overflow_drop, simulation_particle_overflow_oldest);
        CAPTURE(overflow);
        const auto stream = source_of({.rate = 600.0F, .length = endless}, {.life = endless, .radius = 1e-3F, .density = 1000.0F});
        Trial trial{.sources = {entry(simulation_particle_origin_shape, stream)}, .forces = {moved}, .capacity = 100U, .overflow = overflow};
        const auto living = trial.flown(0.5, 30U);
        const bool renewed = overflow == simulation_particle_overflow_oldest;
        REQUIRE(living.size() == 100U);
        CHECK(std::ranges::is_sorted(living, std::ranges::less{}, &simulation_particle::number));
        CHECK(living.front().number == (renewed ? 200U : 0U));
        CHECK(trial.store().number == (renewed ? 300U : 100U));
        CHECK(std::to_array(trial.store().waiting).front() == (overflow == simulation_particle_overflow_wait ? 200U : 0U));
    }
}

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
        REQUIRE(living.size() < 100U);
        REQUIRE(trial.store().number > 500U);
        CHECK(living.front().source == 0U);
    }
}

TEST_CASE("each cell of a grid gives one birth from its place, in its color and at its moment, however time is cut", "[native][gpu][particles]") {
    @autoreleasepool {
        constexpr auto across = 8U;
        constexpr auto half = 1.0F;
        const auto steps = GENERATE(1U, 7U);
        const auto moment = GENERATE(0.4, 1.0);
        CAPTURE(steps, moment);
        const std::array passing{field_knot{.at = middle - half, .value = {0.0F}}, field_knot{.at = middle + half, .value = {1.0F}}};
        const simulation_particle_reading home{.quantity = simulation_particle_quantity_home};
        const simulation_particle_grid_source sheet{
            .shape = {.center = {middle, middle, middle}, .extent = {half, half, 1e-3F}, .turn = {0.0F, 0.0F, 0.0F, 1.0F}},
            .width = 2.0F * half / across,
            .birth = {.life = endless, .radius = 1e-3F, .velocity = {0.0F, 0.0F, 2.0F}, .density = 1000.0F, .color = {0.0F, 0.0F, 0.0F, 1.0F}}
        };
        const std::array controls{
            following(1U, offsetof(simulation_particle_grid_source, moment), passing, field_blend_linear),
            following(1U, offsetof(simulation_particle_grid_source, birth.color), passing, field_blend_linear)
        };
        Trial trial{.sources = {entry(simulation_particle_origin_grid, sheet, controls)}, .forces = {moved}, .capacity = across * across, .fields = {entry(simulation_field_kind_particle, home)}};
        const auto living = trial.flown(moment, steps);
        const auto homes = trial.living<simulation_particle_home>(simulation_particles_role_homes_before);
        const auto columns = std::ranges::count_if(std::views::indices(across), [&](std::uint32_t column) { return (column + 0.5) / across < moment; });
        REQUIRE(living.size() == static_cast<std::size_t>(columns) * across);
        CHECK(std::ranges::adjacent_find(homes, [](const auto& one, const auto& other) static { return one.place.x == other.place.x && one.place.y == other.place.y; }) == homes.end());
        CHECK(std::ranges::all_of(std::views::zip(living, homes), [&](const auto& pair) {
            const auto& [grain, from] = pair;
            const auto share = (double{from.place.x} - middle + half) / (2.0 * half);
            const auto flown = moment - share;
            return std::abs(double{from.color.x} - share) < 1e-3 && std::abs(double{grain.age} - flown) < 1e-3 && std::abs(double{grain.position.z} - middle - 2.0 * flown) < 2e-3
                   && std::abs(double{grain.position.x} - double{from.place.x}) < 1e-4;
        }));
    }
}

TEST_CASE("a thin source gives every birth it is asked for, inside its box and evenly over it", "[native][gpu][particles]") {
    @autoreleasepool {
        constexpr std::array half{1.0F, 1.0F, 0.02F};
        const auto sheet = source_of({.burst = 2000U, .length = endless}, {.life = endless, .radius = 1e-3F, .density = 1000.0F}, {half[0], half[1], half[2]});
        Trial trial{.sources = {entry(simulation_particle_origin_shape, sheet)}, .forces = {moved}, .capacity = 2000U};
        const auto living = trial.flown(0.1, 1U);
        REQUIRE(living.size() == 2000U);
        CHECK(std::ranges::all_of(living, [&](const simulation_particle& born) {
            return std::abs(born.position.x - middle) <= half[0] && std::abs(born.position.y - middle) <= half[1] && std::abs(born.position.z - middle) <= half[2];
        }));
        CHECK_THAT(static_cast<double>(std::ranges::count_if(living, [](const simulation_particle& born) static { return born.position.x > middle; })), WithinAbs(1000.0, 60.0));
    }
}

TEST_CASE("the children of a shell fly from where and when it ends, in long steps and in short ones alike", "[native][gpu][particles]") {
    @autoreleasepool {
        constexpr auto speed = 5.0F;
        constexpr auto time = 0.8;
        constexpr auto burst = 0.5F;
        const auto steps = GENERATE(2U, 4U, 40U);
        CAPTURE(steps);
        const auto shell = source_of({.burst = 1U, .length = endless}, {.life = burst, .radius = 1e-2F, .velocity = {3.0F, 4.0F, 0.0F}, .density = 1000.0F});
        const simulation_particle_child_source sparks{
            .parents = 1U,
            .occasion = simulation_particle_occasion_death,
            .count = 200U,
            .inherited = 1.0F,
            .birth = {.life = endless, .radius = 1e-3F, .speed = speed, .cone = std::numbers::pi_v<float>, .density = 1000.0F}
        };
        Trial trial{.sources = {entry(simulation_particle_origin_shape, shell), entry(simulation_particle_origin_child, sparks)}, .forces = {fallen, moved}, .capacity = 256U};
        const auto living = trial.flown(time, steps);
        REQUIRE(living.size() == 200U);
        const auto off = std::ranges::max(living | std::views::transform([&](const simulation_particle& spark) {
            const auto across = double{spark.position.x} - middle - 3.0 * time;
            const auto up = double{spark.position.y} - middle - 4.0 * time + 0.5 * fall * time * time;
            return std::abs(std::hypot(across, up, double{spark.position.z} - middle) - speed * (time - burst));
        }));
        CHECK_THAT(off, WithinAbs(0.0, 1e-3));
    }
}

// --- [FORCES]

TEST_CASE("a control follows a reading of the particle, at its birth and in its flight", "[native][gpu][particles]") {
    @autoreleasepool {
        const auto still = source_of({.burst = 1000U, .length = endless}, {.life = endless, .radius = 1e-3F, .density = 1000.0F});
        const simulation_particle_reading draw{.quantity = simulation_particle_quantity_draw, .seed = 5U};
        const simulation_particle_reading age{.quantity = simulation_particle_quantity_age};
        const std::array widths{field_knot{.at = 0.0F, .value = {1e-3F}}, field_knot{.at = 1.0F, .value = {3e-3F}}};
        const std::array ends{field_knot{.at = 0.25F, .value = {0.0F}}, field_knot{.at = 0.25F, .value = {1.0F}}};
        const std::array spread{following(1U, offsetof(simulation_particle_shape_source, birth.radius), widths, field_blend_linear)};
        const std::array ending{following(2U, offsetof(simulation_particle_end, when), ends, field_blend_step)};
        const simulation_particle_end end{};
        Trial trial{
            .sources = {entry(simulation_particle_origin_shape, still, spread)},
            .forces = {entry(simulation_particle_force_end, end, ending)},
            .capacity = 1000U,
            .fields = {entry(simulation_field_kind_particle, draw), entry(simulation_field_kind_particle, age)}
        };
        const auto [thinnest, widest] = std::ranges::minmax(trial.flown(0.1, 1U) | std::views::transform(&simulation_particle::radius) | std::ranges::to<std::vector>());
        CHECK_THAT(thinnest, WithinAbs(1e-3, 2e-5));
        CHECK_THAT(widest, WithinAbs(3e-3, 2e-5));
        CHECK(trial.flown(0.1, 1U).size() == 1000U);
        CHECK(trial.flown(0.3, 2U).empty());
    }
}

TEST_CASE("sand falls at the speed its drag balances", "[native][gpu][particles]") {
    @autoreleasepool {
        constexpr auto radius = 1e-4;
        constexpr auto density = 2650.0;
        const auto air = simulation_medium_air;
        const auto grain = source_of({.burst = 1U, .length = endless}, {.life = endless, .radius = static_cast<float>(radius), .density = static_cast<float>(density)});
        Trial trial{.sources = {entry(simulation_particle_origin_shape, grain)}, .forces = {fallen, entry(simulation_particle_force_air, simulation_particle_air_still), moved}, .capacity = 4U};
        const auto speed = -double{trial.flown(2.0, 100U).front().velocity.y};
        const auto reynolds = 2.0 * double{air.density} * speed * radius / double{air.viscosity};
        CHECK_THAT(speed * (1.0 + 0.15 * std::pow(reynolds, 0.687)), WithinRel(2.0 * density * radius * radius * fall / (9.0 * double{air.viscosity}), 0.015));
    }
}

TEST_CASE("swirls push with the root mean square they state, in space and in a plane", "[native][gpu][particles]") {
    @autoreleasepool {
        constexpr auto strength = 3.0F;
        constexpr auto interval = 0.1;
        const auto flat = GENERATE(0U, 1U);
        CAPTURE(flat);
        const auto cloud = source_of({.burst = 20000U, .length = endless}, {.life = endless, .radius = 1e-3F, .density = 1000.0F}, {0.8F * middle, 0.8F * middle, 0.8F * middle});
        const simulation_particle_turbulence swirls{.strength = strength, .size = 2.0F, .roughness = 0.5F, .octaves = 1U, .form = simulation_turbulence_form_push};
        Trial trial{.sources = {entry(simulation_particle_origin_shape, cloud)}, .forces = {entry(simulation_particle_force_turbulence, swirls), moved}, .capacity = 20000U, .flat = flat};
        const auto living = trial.flown(interval, 1U);
        REQUIRE(living.size() == 20000U);
        const auto squares = std::ranges::fold_left(living, 0.0, [](double sum, const simulation_particle& swirled) static {
            return sum + std::pow(std::hypot(double{swirled.velocity.x}, double{swirled.velocity.y}, double{swirled.velocity.z}), 2.0);
        });
        CHECK_THAT(std::sqrt(squares / static_cast<double>(living.size())) / interval, WithinRel(double{strength}, 0.04));
    }
}

TEST_CASE("a grain of char goes dark sooner than by its glow alone, and with fuel lasts for seconds, less than it burns in still air", "[native][gpu][particles]") {
    @autoreleasepool {
        constexpr auto radius = 5e-4;
        constexpr auto lit = 1300.0;
        constexpr auto dark = 900.0;
        constexpr auto stefan_boltzmann = 5.670374e-8;
        const auto fuel = simulation_particle_burning_char;
        const auto heat = simulation_particle_heat_char;
        const auto glowing = double{fuel.fresh} * double{heat.capacity} * radius * (std::pow(dark, -3.0) - std::pow(lit, -3.0)) / (9.0 * double{heat.emissivity} * stefan_boltzmann);
        const auto burning = double{fuel.fresh} * radius * radius / (2.0 * double{fuel.supply});
        const auto grain =
            source_of({.burst = 1U, .length = endless}, {.life = endless, .radius = static_cast<float>(radius), .temperature = static_cast<float>(lit), .density = 0.9997F * fuel.fresh});
        const simulation_particle_limit held{};
        const simulation_particle_air passing{.wind = {0.5F, 0.0F, 0.0F}, .strength = 1.0F};
        const auto darkened = [&](std::vector<field_node> forces, double interval) {
            forces.push_back(entry(simulation_particle_force_heat, heat));
            Trial trial{.sources = {entry(simulation_particle_origin_shape, grain)}, .forces = std::move(forces), .capacity = 4U};
            REQUIRE(std::ranges::any_of(std::views::indices(200U), [&](std::uint32_t) { return double{trial.flown(interval, 1U).front().temperature} < dark; }));
            return trial.time;
        };
        const std::vector cooled{entry(simulation_particle_force_limit, held), entry(simulation_particle_force_air, passing)};
        CHECK(darkened(cooled, 0.005) < glowing);
        const auto lasted = darkened({cooled[0], cooled[1], entry(simulation_particle_force_burning, fuel)}, 0.05);
        CHECK(lasted > 1.0);
        CHECK(lasted < burning);
    }
}

}
