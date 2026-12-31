#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <numbers>
#include <numeric>
#include <ranges>
#include <vector>

#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include "graphics/shading/fields/paths.h"
#include "graphics/simulation/library.hxx"

namespace test::simulation {

namespace {

using Catch::Matchers::WithinAbs;
using Catch::Matchers::WithinRel;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto at_once = 1e6F;
constexpr auto forever = 100.0F;
constexpr auto frame = static_cast<float>(frame_step);
constexpr simulation_fuel gas{.heat = 5e7F, .heat_capacity = 1200.0F, .oxygen = 4.0F, .ignition = 700.0F, .activation = 9000.0F, .rate = 200.0F};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto fastest(const std::vector<std::array<float, 4>>& velocity) -> float {
    return std::ranges::max(velocity | std::views::transform([](const auto& held) static { return std::max({std::abs(held[0]), std::abs(held[1]), std::abs(held[2])}); }));
}

auto sphere_volume(float radius) -> double { return 4.0 / 3.0 * std::numbers::pi * std::pow(double{radius}, 3.0); }

// --- [TESTS] ---------------------------------------------------------------------------

// --- [FLOW]

TEST_CASE_METHOD(Library, "a projected flow carries as much into every free cell as out of it", "[native][gpu][simulation]") {
    const auto [solver, blocked, requested] = GENERATE(table<simulation_solver, bool, std::uint32_t>(
        {{simulation_solver_transform, false, 32U}, {simulation_solver_multigrid, false, 32U}, {simulation_solver_multigrid, false, 60U}, {simulation_solver_automatic, true, 32U}}));
    auto setting = plume(solver, blocked, requested);
    setting.sources.front().active.y = 0.2F;
    std::array<std::uint32_t, 3> cells{};
    simulation_domain_cells_read(&setting.domain, setting.resolution.cell, cells.data());
    const auto side = std::size_t{cells.front()};
    const auto width = setting.domain.size.x / static_cast<float>(side);
    const std::array steps{1UZ, side, side * side};
    const auto velocity = Fluid{*this, setting}.at(0.4, simulation_quantity_velocity);
    const auto gained = [&](std::size_t cell) {
        const std::array at{cell % side, cell / side % side, cell / steps[2] % side};
        const auto away = [&](const simulation_body& body) {
            const auto delta = [&](std::size_t axis, float to) { return (static_cast<float>(at[axis]) + 0.5F) * width - to; };
            return std::hypot(delta(0UZ, body.shape.center.x), delta(1UZ, body.shape.center.y), delta(2UZ, body.shape.center.z)) >= body.shape.radius + 2.0F * width;
        };
        const bool inner = std::ranges::all_of(at, [side](std::size_t place) { return place > 0UZ && place < side - 1UZ; });
        const auto through = [&](std::size_t axis) { return velocity[cell + steps[axis]][axis] - velocity[cell][axis]; };
        return inner && std::ranges::all_of(setting.bodies, away) ? std::abs(through(0UZ) + through(1UZ) + through(2UZ)) : 0.0F;
    };
    const auto peak = fastest(velocity);
    REQUIRE(peak > 0.2F);
    CHECK(std::ranges::max(std::views::indices(velocity.size()) | std::views::transform(gained)) < 0.02F * peak);
}

TEST_CASE_METHOD(Library, "plate drag slows each liquid by its viscosity and leaves its volume fraction intact", "[native][gpu][simulation]") {
    constexpr auto viscosity = 1.0e-6F;
    const bool ink = GENERATE(false, true);
    auto setting = Setting::cube(16U, 0.01F, simulation_side_periodic);
    setting.domain.size.z = std::sqrt(12.0F * viscosity * frame);
    setting.scene.fluid.viscosity = 3.0F * viscosity;
    setting.scene.mixture = {.density = setting.scene.air.density, .viscosity = viscosity, .gap = setting.domain.size.z};
    setting.sources = {{.shape = setting.whole(), .velocity = {.x = 0.1F}, .push = at_once, .active = {0.0F, forever}, .fraction = ink ? 1.0F : 0.0F, .replacement = at_once}};
    const Fluid fluid{*this, setting};
    CHECK_THAT(fastest(fluid.at(frame_step, simulation_quantity_velocity)), WithinRel(ink ? 0.05F : 0.025F, 0.02F));
    const auto fraction = fluid.values(simulation_quantity_mixture);
    CHECK_THAT(summed(fraction), WithinAbs(ink ? static_cast<double>(fraction.size()) : 0.0, 0.01));
}

TEST_CASE_METHOD(Library, "smoke travels as fast as the air at any number of cells a step", "[native][gpu][simulation]") {
    constexpr auto cells = 32U;
    constexpr auto speed = 1.0F;
    auto setting = Setting::cube(cells, 0.01F, simulation_side_periodic);
    setting.resolution.courant = GENERATE(1.0F, 3.0F);
    setting.resolution.refinement = GENERATE(1U, 2U);
    setting.sources = {
        {.shape = setting.whole(), .velocity = {.x = speed}, .push = at_once, .active = {0.0F, forever}},
        given(ball({.x = 0.08F, .y = 0.16F, .z = 0.16F}, 0.04F), {.smoke = 1e-3F}, at_once, {frame, 2.0F * frame})
    };
    const Fluid fluid{*this, setting};
    const auto middle_at = [&](int frames) {
        const auto smoke = fluid.values(frames * frame_step, simulation_quantity_smoke);
        const auto row = std::size_t{cells} * setting.resolution.refinement;
        const auto places =
            std::views::indices(smoke.size()) | std::views::transform([&](std::size_t cell) { return double{smoke[cell]} * (static_cast<double>(cell % row) + 0.5) / static_cast<double>(row); });
        return summed(places) / summed(smoke) * double{setting.domain.size.x};
    };
    const auto start = middle_at(2);
    CHECK_THAT(middle_at(8) - start, WithinRel(6.0 * frame_step * double{speed}, 0.05));
}

TEST_CASE_METHOD(Library, "gas at rest stays at rest while a closed box warms it evenly", "[native][gpu][simulation]") {
    constexpr auto heating = 170.0F;
    constexpr auto duration = 10.0;
    auto setting = Setting::cube(16U, 0.02F, simulation_side_closed);
    setting.resolution.solver = simulation_solver_multigrid;
    setting.scene.fluid = weighty;
    setting.sources = {given(setting.whole(), {.temperature = heating}, 1.0F, {0.0F, forever}, simulation_supply_added)};
    const Fluid fluid{*this, setting};
    CHECK(fastest(fluid.at(duration, simulation_quantity_velocity)) < 0.005F);
    const auto temperature = fluid.values(simulation_quantity_temperature);
    CHECK_THAT(summed(temperature) / static_cast<double>(temperature.size()), WithinRel(double{setting.scene.air.temperature} + double{heating} * duration, 0.005));
}

// --- [MATTER]

TEST_CASE_METHOD(Library, "gas heated evenly in the open keeps its heat and thins its smoke by what it grew", "[native][gpu][simulation]") {
    constexpr auto cells = 16U;
    constexpr auto smoke = 1e-3F;
    constexpr auto hot = 1800.0F;
    auto setting = Setting::cube(cells, 0.02F, simulation_side_open);
    const auto cold = setting.scene.air.temperature;
    setting.sources = {given(setting.whole(), {.smoke = smoke}, at_once, {0.0F, 0.1F * frame}), given(setting.whole(), {.temperature = hot - cold}, 1.0F, {0.0F, 1.0F}, simulation_supply_added)};
    const Fluid fluid{*this, setting};
    constexpr auto middle = std::size_t{cells / 2U} * (1UZ + cells * (1UZ + cells));
    CHECK_THAT(fluid.values(1.0, simulation_quantity_temperature)[middle], WithinRel(hot, 0.01F));
    CHECK_THAT(fluid.values(simulation_quantity_smoke)[middle], WithinRel(smoke * cold / hot, 0.03F));
}

TEST_CASE_METHOD(Library, "smoke in a closed box is lost neither to a heater nor to a body that moves through it", "[native][gpu][simulation]") {
    constexpr auto speed = 0.3F;
    const auto placed = [](int at) static { return simulation_body{.shape = ball({.x = 0.14F + speed * frame * static_cast<float>(at), .y = 0.3F, .z = 0.24F}, 0.07F), .velocity = {.x = speed}}; };
    auto setting = Setting::cube(24U, 0.02F, simulation_side_closed);
    setting.scene.fluid = weighty;
    setting.sources = {given(setting.whole(), {.smoke = 1e-3F}, at_once, {0.0F, frame}), given(ball({.x = 0.24F, .y = 0.08F, .z = 0.24F}, 0.05F), {.temperature = 900.0F}, 60.0F, {frame, forever})};
    setting.bodies = {placed(0)};
    const Fluid fluid{*this, setting};
    const auto before = summed(fluid.values(frame_step, simulation_quantity_smoke));
    std::ranges::for_each(std::views::iota(1, 40), [&](int at) {
        setting.bodies = {placed(at)};
        fluid.edit(setting);
        fluid.world.reach((at + 1) * frame_step);
    });
    REQUIRE(std::ranges::max(fluid.values(simulation_quantity_temperature)) > 800.0F);
    CHECK_THAT(summed(fluid.values(simulation_quantity_smoke)), WithinRel(before, 0.02));
}

TEST_CASE_METHOD(Library, "a source smaller than a cell gives its whole amount wherever it stands", "[native][gpu][simulation]") {
    constexpr auto density = 50.0F;
    constexpr auto rate = 10.0F;
    constexpr auto duration = 0.1;
    const auto radius = GENERATE(0.004F, 0.015F, 0.035F);
    const auto place = 0.16F + GENERATE(0.0F, 0.005F, 0.01F);
    auto setting = Setting::cube(16U, 0.02F, simulation_side_closed);
    setting.sources = {given(ball({.x = place, .y = place, .z = place}, radius), {.smoke = density}, rate, {0.0F, static_cast<float>(duration)}, simulation_supply_added)};
    CHECK_THAT(summed(Fluid{*this, setting}.values(duration, simulation_quantity_smoke)) * std::pow(double{setting.resolution.cell}, 3.0),
        WithinRel(sphere_volume(radius) * double{density * rate} * duration, 0.06));
}

// --- [WALLS]

TEST_CASE_METHOD(Library, "a wall thinner than a cell keeps what is on one side of it there", "[native][gpu][simulation]") {
    constexpr auto cells = 16U;
    const auto shift = GENERATE(0.0F, 0.005F, 0.01F);
    auto setting = Setting::cube(cells, 0.02F, simulation_side_closed);
    setting.bodies = {{.shape = {.center = {.x = 0.16F + shift, .y = 0.16F, .z = 0.16F}, .extent = {.x = 0.002F, .y = 0.32F, .z = 0.32F}}}};
    setting.sources = {
        given({.center = {.x = 0.04F, .y = 0.16F, .z = 0.16F}, .extent = {.x = 0.04F, .y = 0.32F, .z = 0.32F}}, {.smoke = 1e-3F}, at_once, {0.0F, frame}),
        {.shape = ball({.x = 0.08F, .y = 0.08F, .z = 0.16F}, 0.05F), .velocity = {.x = 1.0F}, .push = 50.0F, .active = {0.0F, forever}}
    };
    const auto smoke = Fluid{*this, setting}.values(1.0, simulation_quantity_smoke);
    const auto total = summed(smoke);
    auto beyond = std::views::indices(smoke.size()) | std::views::filter([](std::size_t at) static { return at % cells >= 10UZ; }) | std::views::transform([&](std::size_t at) { return smoke[at]; });
    REQUIRE(total > 0.0);
    CHECK(summed(beyond) < 1e-6 * total);
}

TEST_CASE_METHOD(Library, "a warm wall warms what stands beside it and nothing at the far side of a closed box", "[native][gpu][simulation]") {
    constexpr auto across = 32UZ;
    Setting setting{.domain = {.size = {.x = 0.32F, .y = 0.16F, .z = 0.02F}}};
    setting.resolution.refinement = 2U;
    setting.bodies = {{.shape = {.center = {.x = 0.02F, .y = 0.08F, .z = 0.01F}, .extent = {.x = 0.02F, .y = 0.08F, .z = 0.01F}}, .temperature = 900.0F, .warming = 20.0F}};
    const auto temperature = Fluid{*this, setting}.values(0.1, simulation_quantity_temperature);
    REQUIRE(temperature.size() == across * 16UZ);
    const auto column = [&](std::size_t place) {
        return temperature | std::views::drop(place) | std::views::stride(across) | std::views::transform([&](float value) { return value - setting.scene.air.temperature; });
    };
    CHECK(std::ranges::min(column(4UZ)) > 50.0F);
    CHECK_THAT(std::ranges::max(column(across - 1UZ)), WithinAbs(0.0, 1.0));
}

// --- [FIRE]

TEST_CASE_METHOD(Library, "a sealed box of mixed fuel burns to the heat it holds", "[native][gpu][simulation]") {
    constexpr auto share = 0.05F;
    auto setting = Setting::cube(8U, 0.025F, simulation_side_closed);
    const auto lit = setting.scene.air.temperature + 800.0F;
    setting.scene.fuel = gas;
    setting.sources = {given(setting.whole(), {.temperature = lit, .fuel = share}, 1e4F, {0.0F, 0.5F * frame})};
    const auto [coolest, hottest] = std::ranges::minmax(Fluid{*this, setting}.values(0.5, simulation_quantity_temperature));
    CHECK_THAT(hottest, WithinRel(lit + gas.heat / gas.heat_capacity * share, 0.02F));
    CHECK_THAT(coolest, WithinRel(hottest, 0.02F));
}

TEST_CASE_METHOD(Library, "a burner gives the heat of its fuel on coarse and fine cells, in a flame of one height", "[native][gpu][simulation]") {
    constexpr auto mass_rate = 0.12F;
    constexpr auto burner = ball({.x = 0.32F, .y = 0.06F, .z = 0.32F}, 0.05F);
    auto hearth = Setting::cube(1U, 0.64F, simulation_side_open);
    hearth.domain.size.y = 2.0F * hearth.domain.size.x;
    hearth.domain.lower[1] = simulation_side_closed;
    hearth.scene.fluid = weighty;
    hearth.scene.fuel = gas;
    hearth.scene.fuel.gas_absorption = 0.5F;
    hearth.scene.fuel.mixing = 1.0F;
    hearth.sources = {given(burner, {.fuel = 1.0F}, mass_rate, {0.0F, forever}, simulation_supply_added), given(burner, {.temperature = 1200.0F}, 20.0F, {0.0F, forever})};
    const auto burning = [&](std::size_t cells) {
        const auto cell = double{hearth.domain.size.x} / static_cast<double>(cells);
        hearth.resolution.cell = static_cast<float>(cell);
        const Fluid fluid{*this, hearth};
        std::vector<double> rows(2UZ * cells);
        std::ranges::for_each(std::views::iota(60, 120), [&](int at) {
            const auto heat = fluid.values(at * frame_step, simulation_quantity_heat);
            std::ranges::for_each(std::views::indices(heat.size()), [&](std::size_t place) { rows[place / cells % rows.size()] += double{heat[place]}; });
        });
        std::inclusive_scan(rows.begin(), rows.end(), rows.begin());
        const auto below = std::ranges::distance(rows.begin(), std::ranges::lower_bound(rows, 0.9 * rows.back()));
        return std::array{rows.back() * std::pow(cell, 3.0) * frame_step, static_cast<double>(below + 1) * cell};
    };
    const auto stated = sphere_volume(burner.radius) * double{hearth.scene.air.density * mass_rate * hearth.scene.fuel.heat};
    const auto [coarse_heat, coarse_height] = burning(24UZ);
    const auto [fine_heat, fine_height] = burning(48UZ);
    CHECK_THAT(coarse_heat, WithinRel(stated, 0.15));
    CHECK_THAT(fine_heat, WithinRel(stated, 0.15));
    CHECK_THAT(coarse_height, WithinRel(fine_height, 0.3));
}

// --- [STROKES]

TEST_CASE_METHOD(Library, "a fluid keeps the stroke it was given after its caller moves the places it was drawn through", "[native][gpu][simulation]") {
    constexpr auto cells = 16U;
    auto setting = Setting::cube(cells, 0.02F, simulation_side_closed);
    std::array places{
        field_waypoint{.position = {.x = 0.06F, .y = 0.06F, .z = 0.16F}, .width = 0.04F, .facing = {.x = 0, .y = 0, .z = 1}, .pressure = 1.0F, .from = field_none},
        field_waypoint{.position = {.x = 0.06F, .y = 0.26F, .z = 0.16F}, .width = 0.04F, .facing = {.x = 0, .y = 0, .z = 1}, .pressure = 1.0F, .from = 0U}
    };
    const field_stroke stroke{.waypoints = {.first = places.data(), .count = places.size()}, .width = 1.0F, .reach = 0.04F, .reading = field_stroke_reading_place};
    const field_node node{.type = field_kind_stroke, .record = &stroke};
    setting.scene.follows = {.fields = &node, .field_count = 1U};
    auto shape = setting.whole();
    shape.field = 1U;
    shape.measure = simulation_shape_measure_distance;
    setting.sources = {given(shape, {.smoke = 1.0F}, at_once, {0.0F, forever})};
    const Fluid kept{*this, setting};
    kept.edit(setting);
    std::ranges::for_each(places, [](field_waypoint& place) static { place.position.x = 0.26F; });

    const auto leaning = [&](const Fluid& fluid) {
        const auto smoke = fluid.values(frame_step, simulation_quantity_smoke);
        return std::ranges::fold_left(std::views::indices(smoke.size()), 0.0, [&](double sum, std::size_t at) { return sum + (at % cells < cells / 2U ? -1.0 : 1.0) * double{smoke[at]}; });
    };
    CHECK(leaning(kept) < 0.0);
    CHECK(leaning(Fluid{*this, setting}) > 0.0);
}

}

}
