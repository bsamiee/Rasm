#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <numbers>
#include <numeric>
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
using test::metal::Supplied;

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr auto endless = std::numeric_limits<float>::infinity();
constexpr auto middle = 50.0F;

auto point_source(const simulation_particle_emission& emission, const simulation_particle_birth& birth) -> simulation_particle_shape_source {
    return {.shape = {.center = {middle, middle, middle}, .extent = {1e-6F, 1e-6F, 1e-6F}, .turn = {0.0F, 0.0F, 0.0F, 1.0F}}, .emission = emission, .birth = birth, .even = 1U};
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
        const auto particles = stage.buffer(std::vector<simulation_particle>(capacity));
        const auto order = stage.buffer(std::vector<std::uint32_t>((capacity / 4U + 1U) * 4U));
        const auto store = stage.buffer(std::vector<simulation_particle_store>(1U));
        const std::array next{
            Supplied{.role = simulation_particles_role_particles, .object = particles},
            Supplied{.role = simulation_particles_role_order, .object = order},
            Supplied{.role = simulation_particles_role_store, .object = store}
        };
        stage.run(simulation_particles_plan, stated, next, before);
        before = {
            {.role = simulation_particles_role_before, .object = particles},
            {.role = simulation_particles_role_order_before, .object = order},
            {.role = simulation_particles_role_store_before, .object = store}
        };
        time += interval;
    }

    template <typename Item>
    auto held(simulation_particles_role role) const -> std::vector<Item> {
        return test::metal::buffer_span<const Item>(static_cast<id<MTLBuffer>>(before.at(role).object)) | std::ranges::to<std::vector>();
    }

    auto store() const -> simulation_particle_store { return held<simulation_particle_store>(simulation_particles_role_store_before).front(); }

    auto living() const -> std::vector<simulation_particle> {
        const auto particles = held<simulation_particle>(simulation_particles_role_before);
        return held<std::uint32_t>(simulation_particles_role_order_before) | std::views::take(store().living) | std::views::transform([&particles](std::uint32_t place) {
            return particles.at(place);
        }) | std::ranges::to<std::vector>();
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

TEST_CASE("nothing is born while a pulse rests, and one long step finds a burst at its age", "[native][gpu][particles]") {
    struct Moment {
        double time;
        std::size_t born;
        double youngest;
    };

    @autoreleasepool {
        const auto steps = GENERATE(1U, 7U);
        const auto moment = GENERATE(Moment{.time = 0.16, .born = 2U, .youngest = 0.01}, Moment{.time = 0.69, .born = 2U, .youngest = 0.54}, Moment{.time = 0.83, .born = 3U, .youngest = 0.08});
        CAPTURE(steps, moment.time);
        const auto pulses = point_source({.rate = 10.0F, .length = endless, .on = 0.2F, .off = 0.5F}, {.life = endless, .radius = 1e-3F, .density = 1000.0F});
        const auto burst = point_source({.burst = 5U, .start = 0.1F, .length = 1.0F}, {.life = endless, .radius = 1e-3F, .density = 1000.0F});
        Trial trial{
            .sources = {entry(simulation_particle_origin_shape, pulses), entry(simulation_particle_origin_shape, burst)},
            .forces = {entry(simulation_particle_force_move, simulation_particle_move_plain)},
            .capacity = 64U
        };
        std::ranges::for_each(std::views::indices(steps), [&](std::uint32_t) { trial.step(moment.time / steps); });
        const auto of_source = [living = trial.living()](std::uint16_t source) {
            return living
                   | std::views::filter([source](const simulation_particle& born) { return born.source == source; })
                   | std::views::transform(&simulation_particle::age)
                   | std::ranges::to<std::vector>();
        };
        const auto pulsed = of_source(0U);
        const auto thrown = of_source(1U);
        REQUIRE(pulsed.size() == moment.born);
        REQUIRE(thrown.size() == 5U);
        CHECK_THAT(std::ranges::min(pulsed), WithinAbs(moment.youngest, 1e-3));
        CHECK_THAT(thrown.front(), WithinAbs(moment.time - 0.1, 1e-3));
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
        CHECK(trial.store().number == (renewed ? 300U : 100U));
        CHECK(std::to_array(trial.store().waiting).front() == (overflow == simulation_particle_overflow_wait ? 200U : 0U));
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

TEST_CASE("sand falls at the speed its drag balances", "[native][gpu][particles]") {
    @autoreleasepool {
        constexpr auto radius = 1e-4F;
        constexpr auto density = 2650.0F;
        constexpr auto fall = 9.80665F;
        const auto air = simulation_medium_air;
        const auto balance = std::ranges::fold_left(std::views::indices(64), 1.0F, [&](float speed, int) {
            const auto reynolds = 2.0F * air.density * speed * radius / air.viscosity;
            const auto free = 2.0F * density * radius * radius * fall / (9.0F * air.viscosity);
            return std::midpoint(speed, free / (1.0F + 0.15F * std::pow(reynolds, 0.687F)));
        });
        const auto grain = point_source({.burst = 1U, .length = endless}, {.life = endless, .radius = radius, .density = density});
        Trial trial{
            .sources = {entry(simulation_particle_origin_shape, grain)},
            .forces =
                {entry(simulation_particle_force_gravity, simulation_particle_gravity_earth),
                    entry(simulation_particle_force_air, simulation_particle_air_still),
                    entry(simulation_particle_force_move, simulation_particle_move_plain)},
            .capacity = 4U
        };
        std::ranges::for_each(std::views::indices(100U), [&](std::uint32_t) { trial.step(0.02); });
        CHECK_THAT(-trial.living().front().velocity.y, WithinRel(balance, 0.01F));
    }
}

TEST_CASE("a thin source gives every birth it is asked for, inside its box and evenly over it", "[native][gpu][particles]") {
    @autoreleasepool {
        constexpr auto half = 1.0F;
        constexpr auto thin = 0.02F;
        auto sheet = point_source({.burst = 2000U, .length = endless}, {.life = endless, .radius = 1e-3F, .density = 1000.0F});
        sheet.shape.extent = {half, half, thin};
        Trial trial{.sources = {entry(simulation_particle_origin_shape, sheet)}, .forces = {entry(simulation_particle_force_move, simulation_particle_move_plain)}, .capacity = 2000U};
        trial.step(0.1);
        const auto living = trial.living();
        REQUIRE(living.size() == 2000U);
        CHECK(std::ranges::all_of(living,
            [&](const simulation_particle& born) { return std::abs(born.position.x - middle) <= half && std::abs(born.position.y - middle) <= half && std::abs(born.position.z - middle) <= thin; }));
        const auto right = std::ranges::count_if(living, [](const simulation_particle& born) { return born.position.x > middle; });
        CHECK_THAT(static_cast<double>(right), WithinAbs(1000.0, 60.0));
    }
}

TEST_CASE("swirls push with the root mean square they state, in space and in a plane", "[native][gpu][particles]") {
    @autoreleasepool {
        constexpr auto strength = 3.0F;
        constexpr auto interval = 0.1;
        const auto flat = GENERATE(0U, 1U);
        CAPTURE(flat);
        auto cloud = point_source({.burst = 20000U, .length = endless}, {.life = endless, .radius = 1e-3F, .density = 1000.0F});
        cloud.shape.extent = {0.8F * middle, 0.8F * middle, 0.8F * middle};
        const simulation_particle_turbulence swirls{.strength = strength, .size = 2.0F, .roughness = 0.5F, .octaves = 1U, .form = simulation_turbulence_form_push};
        Trial trial{
            .sources = {entry(simulation_particle_origin_shape, cloud)},
            .forces = {entry(simulation_particle_force_turbulence, swirls), entry(simulation_particle_force_move, simulation_particle_move_plain)},
            .capacity = 20000U,
            .flat = flat
        };
        trial.step(interval);
        const auto living = trial.living();
        REQUIRE(living.size() == 20000U);
        const auto squares = std::ranges::fold_left(living, 0.0, [](double sum, const simulation_particle& moved) static {
            return sum + std::pow(std::hypot(double{moved.velocity.x}, double{moved.velocity.y}, double{moved.velocity.z}), 2.0);
        });
        CHECK_THAT(std::sqrt(squares / static_cast<double>(living.size())) / interval, WithinRel(double{strength}, 0.04));
    }
}

TEST_CASE("the children of a shell fly from where and when it ends", "[native][gpu][particles]") {
    @autoreleasepool {
        constexpr auto speed = 5.0F;
        constexpr auto flown = 0.8;
        constexpr auto burst = 0.5F;
        const auto shell = point_source({.burst = 1U, .length = endless}, {.life = burst, .radius = 1e-2F, .velocity = {3.0F, 4.0F, 0.0F}, .density = 1000.0F});
        const simulation_particle_child_source sparks{
            .parents = 1U,
            .occasion = simulation_particle_occasion_death,
            .count = 200U,
            .inherited = 1.0F,
            .birth = {.life = endless, .radius = 1e-3F, .speed = speed, .cone = std::numbers::pi_v<float>, .density = 1000.0F}
        };
        Trial trial{
            .sources = {entry(simulation_particle_origin_shape, shell), entry(simulation_particle_origin_child, sparks)},
            .forces = {entry(simulation_particle_force_gravity, simulation_particle_gravity_earth), entry(simulation_particle_force_move, simulation_particle_move_plain)},
            .capacity = 256U
        };
        std::ranges::for_each(std::views::indices(4U), [&](std::uint32_t) { trial.step(flown / 4.0); });
        const auto living = trial.living();
        REQUIRE(living.size() == 200U);
        const auto off = std::ranges::max(living | std::views::transform([&](const simulation_particle& spark) {
            const auto across = double{spark.position.x} - middle - 3.0 * flown;
            const auto up = double{spark.position.y} - middle - 4.0 * flown + 0.5 * 9.80665 * flown * flown;
            return std::abs(std::hypot(across, up, double{spark.position.z} - middle) - speed * (flown - burst));
        }));
        CHECK_THAT(off, WithinAbs(0.0, 1e-3));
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
