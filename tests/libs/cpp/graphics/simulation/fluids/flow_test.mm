#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/generators/catch_generators_range.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <numbers>
#include <numeric>
#include <ranges>
#include <span>
#include <vector>

#include "../library.hpp"

namespace {

using Catch::Matchers::WithinAbs;
using Catch::Matchers::WithinRel;
using test::simulation::air;
using test::simulation::ball;
using test::simulation::Fluid;
using test::simulation::gas;
using test::simulation::Library;
using test::simulation::Plume;

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(Library, "a projected flow carries as much into every free cell as out of it", "[native][gpu][simulation]") {
    const auto [solver, blocked] = GENERATE(table<simulation_solver, bool>({{simulation_solver_transform, false}, {simulation_solver_multigrid, false}, {simulation_solver_automatic, true}}));
    const Plume plume{solver, blocked};
    const auto velocity = Fluid{*this, plume.clock, plume.domain, plume.resolution, plume.scene}.at(0.4, simulation_quantity_velocity);
    const auto flow = [&](std::array<std::size_t, 3> at, std::size_t axis) { return velocity[at[0] + Plume::cells * (at[1] + Plume::cells * at[2])][axis]; };
    const auto fastest = std::ranges::max(velocity | std::views::transform([](const auto& held) static { return std::max({std::abs(held[0]), std::abs(held[1]), std::abs(held[2])}); }));
    const auto cells = std::views::indices(Plume::cells * Plume::cells * Plume::cells)
                       | std::views::transform([](std::size_t cell) static { return std::array{cell % Plume::cells, cell / Plume::cells % Plume::cells, cell / (Plume::cells * Plume::cells)}; });
    const auto inner = [](const std::array<std::size_t, 3>& at) static { return std::ranges::all_of(at, [](std::size_t place) static { return place > 0U && place + 1U < Plume::cells; }); };
    const auto worst = std::ranges::max(cells | std::views::filter(inner) | std::views::transform([&](const std::array<std::size_t, 3>& at) {
        const auto [x, y, z] = at;
        const auto gained = flow({x + 1U, y, z}, 0U) - flow(at, 0U) + flow({x, y + 1U, z}, 1U) - flow(at, 1U) + flow({x, y, z + 1U}, 2U) - flow(at, 2U);
        return blocked && Plume::near(at, Plume::body, 0.09F + 2.0F * Plume::cell) ? 0.0F : std::abs(gained);
    }));
    REQUIRE(fastest > 0.2F);
    CHECK_THAT(worst / fastest, WithinAbs(0.0, 0.02));
}

TEST_CASE_METHOD(Library, "a sealed box of mixed fuel burns to the heat it holds", "[native][gpu][simulation]") {
    constexpr auto preheat = 800.0F;
    constexpr auto share = 0.05F;
    simulation_fluid_source filled{};
    filled.shape = {.center = {.x = 0.1F, .y = 0.1F, .z = 0.1F}, .extent = {.x = 1.0F, .y = 1.0F, .z = 1.0F}};
    filled.matter = {.temperature = air.temperature + preheat, .fuel = share};
    filled.rates = {.temperature = 1e4F, .fuel = 1e4F};
    filled.active = {0.0F, 1.0F / 120.0F};
    simulation_fluid_scene scene{};
    scene.air = air;
    scene.sources = {.first = &filled, .count = 1U};
    scene.fuel = gas;
    const simulation_domain sealed{.size = {.x = 0.2F, .y = 0.2F, .z = 0.2F}, .lower = {}, .upper = {}};
    const simulation_resolution resolution{.cell = 0.025F, .refinement = 1U, .courant = 2.0F, .steps = 1U, .cycles = 1U, .solver = simulation_solver_transform};
    const Fluid fluid{*this, {.frame = 1.0 / 60.0, .history = 0U}, sealed, resolution, scene};
    fluid.world.reach(0.5);
    const auto [coolest, hottest] = std::ranges::minmax(fluid.values(simulation_quantity_temperature));
    CHECK_THAT(hottest, WithinRel(air.temperature + preheat + gas.heat / gas.heat_capacity * share, 0.02F));
    CHECK_THAT(coolest, WithinRel(hottest, 0.02F));
}

struct Chamber {
    static constexpr auto frame = 1.0F / 60.0F;
    static constexpr auto forever = 100.0F;

    std::size_t cells;
    float side;
    std::array<simulation_fluid_source, 2> sources{};
    simulation_clock clock;
    simulation_domain domain;
    simulation_resolution resolution;
    simulation_fluid_scene scene{};

    Chamber(std::size_t count, float cell, simulation_side border, float length)
        : cells{count},
          side{static_cast<float>(count) * cell},
          clock{.frame = length, .history = 0U},
          domain{.size = {.x = side, .y = side, .z = side}, .lower = {border, border, border}, .upper = {border, border, border}},
          resolution{.cell = cell, .refinement = 1U, .courant = 1.0F, .steps = 16U, .cycles = 6U, .solver = simulation_solver_automatic} {
        scene.air = air;
        scene.fluid.sharpness = 1.0F;
        scene.sources = {.first = sources.data(), .count = static_cast<std::uint32_t>(sources.size())};
    }

    auto middle() const -> packed_float3 { return {.x = 0.5F * side, .y = 0.5F * side, .z = 0.5F * side}; }

    auto whole() const -> simulation_shape { return {.center = middle(), .extent = {.x = side, .y = side, .z = side}}; }

    auto central() const -> std::size_t { return cells / 2U * (1U + cells * (1U + cells)); }

    auto volume() const -> double { return std::pow(static_cast<double>(resolution.cell), 3.0); }
};

auto summed(const std::vector<float>& values) -> double { return std::ranges::fold_left(values, 0.0, std::plus{}); }

TEST_CASE_METHOD(Library, "gas heated evenly in the open keeps its heat and thins its smoke by what it grew", "[native][gpu][simulation]") {
    constexpr auto smoke = 1e-3F;
    constexpr auto hot = 1800.0F;
    Chamber chamber{16U, 0.02F, simulation_side_open, Chamber::frame};
    chamber.sources[0].shape = chamber.whole();
    chamber.sources[0].matter = {.smoke = smoke, .color = {1.0F, 1.0F, 1.0F}};
    chamber.sources[0].rates = {.smoke = 1e6F};
    chamber.sources[0].active = {0.0F, 0.1F * Chamber::frame};
    chamber.sources[1].shape = chamber.whole();
    chamber.sources[1].supply = simulation_supply_added;
    chamber.sources[1].matter = {.temperature = hot - air.temperature};
    chamber.sources[1].rates = {.temperature = 1.0F};
    chamber.sources[1].active = {0.0F, 1.0F};
    const Fluid fluid{*this, chamber.clock, chamber.domain, chamber.resolution, chamber.scene};
    fluid.world.reach(1.0);
    CHECK_THAT(fluid.values(simulation_quantity_temperature)[chamber.central()], WithinRel(hot, 0.01F));
    CHECK_THAT(fluid.values(simulation_quantity_smoke)[chamber.central()], WithinRel(smoke * air.temperature / hot, 0.03F));
}

TEST_CASE_METHOD(Library, "a warm ball let go rises as its weight moves it and the air around it", "[native][gpu][simulation]") {
    constexpr auto warm = 600.0F;
    constexpr auto gravity = 9.81F;
    constexpr auto instant = 1e-2F;
    constexpr auto radius = 5.0F;
    Chamber chamber{40U, 0.01F, simulation_side_closed, instant};
    chamber.sources[0].shape = ball(chamber.middle(), radius * chamber.resolution.cell);
    chamber.sources[0].matter = {.temperature = warm};
    chamber.sources[0].rates = {.temperature = 1e6F};
    chamber.sources[0].active = {0.0F, instant};
    const Fluid fluid{*this, chamber.clock, chamber.domain, chamber.resolution, chamber.scene};
    fluid.world.reach(instant);
    chamber.scene.sources.count = 0U;
    chamber.scene.fluid.gravity = {.x = 0.0F, .y = -gravity, .z = 0.0F};
    chamber.scene.fluid.buoyancy = 1.0F;
    fluid.edit(chamber.scene);
    fluid.world.reach(2.0 * static_cast<double>(instant));
    const auto velocity = fluid.stored(simulation_quantity_velocity);
    const auto half = 0.5F * static_cast<float>(chamber.cells);
    const auto rising = std::views::indices(velocity.size()) | std::views::filter([&](std::size_t cell) {
        const std::array place{cell % chamber.cells, cell / chamber.cells % chamber.cells, cell / (chamber.cells * chamber.cells)};
        return std::hypot(static_cast<float>(place[0]) + 0.5F - half, static_cast<float>(place[1]) - half, static_cast<float>(place[2]) + 0.5F - half) < radius - 1.5F;
    }) | std::views::transform([&](std::size_t cell) {
        return velocity[cell][1];
    }) | std::ranges::to<std::vector>();
    const auto lightness = air.temperature / warm;
    const auto expected = gravity * (1.0F - lightness) / (lightness + 0.5F);
    CHECK_THAT(std::ranges::fold_left(rising, 0.0F, std::plus{}) / static_cast<float>(rising.size()) / instant, WithinRel(expected, 0.1F));
}

TEST_CASE_METHOD(Library, "a heater warms the smoke around it and takes none of it away", "[native][gpu][simulation]") {
    Chamber chamber{16U, 0.02F, simulation_side_closed, Chamber::frame};
    chamber.sources[0].shape = chamber.whole();
    chamber.sources[0].matter = {.smoke = 1e-3F, .color = {1.0F, 1.0F, 1.0F}};
    chamber.sources[0].rates = {.smoke = 1e6F};
    chamber.sources[0].active = {0.0F, Chamber::frame};
    chamber.sources[1].shape = ball(chamber.middle(), 0.05F);
    chamber.sources[1].matter = {.temperature = 900.0F};
    chamber.sources[1].rates = {.temperature = 60.0F};
    chamber.sources[1].active = {Chamber::frame, Chamber::forever};
    chamber.scene.fluid.gravity = {.x = 0.0F, .y = -9.81F, .z = 0.0F};
    chamber.scene.fluid.buoyancy = 1.0F;
    const Fluid fluid{*this, chamber.clock, chamber.domain, chamber.resolution, chamber.scene};
    const auto mass = [&] { return summed(fluid.values(simulation_quantity_smoke)); };
    fluid.world.reach(static_cast<double>(Chamber::frame));
    const auto before = mass();
    fluid.world.reach(0.25);
    REQUIRE(std::ranges::max(fluid.values(simulation_quantity_temperature)) > 800.0F);
    CHECK_THAT(mass(), WithinRel(before, 0.002));
}

TEST_CASE_METHOD(Library, "smoke travels as fast as the air at any number of cells a step", "[native][gpu][simulation]") {
    constexpr auto speed = 1.0F;
    constexpr auto pushed = 2.0F * Chamber::frame;
    const auto courant = GENERATE(1.0F, 3.0F);
    const auto refinement = GENERATE(1U, 2U);
    Chamber chamber{32U, 0.01F, simulation_side_periodic, Chamber::frame};
    chamber.resolution.courant = courant;
    chamber.resolution.refinement = refinement;
    chamber.sources[0].shape = chamber.whole();
    chamber.sources[0].velocity = {.x = speed, .y = 0.0F, .z = 0.0F};
    chamber.sources[0].push = 1e6F;
    chamber.sources[0].active = {0.0F, Chamber::forever};
    chamber.sources[1].shape = ball({.x = 0.08F, .y = 0.16F, .z = 0.16F}, 0.04F);
    chamber.sources[1].matter = {.smoke = 1e-3F, .color = {1.0F, 1.0F, 1.0F}};
    chamber.sources[1].rates = {.smoke = 1e6F};
    chamber.sources[1].active = {Chamber::frame, pushed};
    const Fluid fluid{*this, chamber.clock, chamber.domain, chamber.resolution, chamber.scene};
    const auto middle = [&] {
        const auto smoke = fluid.values(simulation_quantity_smoke);
        const auto row = chamber.cells * refinement;
        const auto places = std::views::indices(smoke.size()) | std::views::transform([&](std::size_t cell) { return static_cast<double>(smoke[cell]) * (static_cast<double>(cell % row) + 0.5); });
        return std::ranges::fold_left(places, 0.0, std::plus{}) / summed(smoke) / static_cast<double>(row) * static_cast<double>(chamber.side);
    };
    fluid.world.reach(static_cast<double>(pushed));
    const auto start = middle();
    fluid.world.reach(static_cast<double>(pushed + 6.0F * Chamber::frame));
    CHECK_THAT(middle() - start, WithinRel(static_cast<double>(6.0F * Chamber::frame * speed), 0.05));
}

TEST_CASE_METHOD(Library, "gas at rest stays at rest while a closed box warms it evenly", "[native][gpu][simulation]") {
    constexpr auto seconds = 10.0F;
    Chamber chamber{16U, 0.02F, simulation_side_closed, Chamber::frame};
    chamber.resolution.solver = simulation_solver_multigrid;
    chamber.sources[0].shape = chamber.whole();
    chamber.sources[0].supply = simulation_supply_added;
    chamber.sources[0].matter = {.temperature = 170.0F};
    chamber.sources[0].rates = {.temperature = 1.0F};
    chamber.sources[0].active = {0.0F, Chamber::forever};
    chamber.scene.sources.count = 1U;
    chamber.scene.fluid.gravity = {.x = 0.0F, .y = -9.81F, .z = 0.0F};
    chamber.scene.fluid.buoyancy = 1.0F;
    const Fluid fluid{*this, chamber.clock, chamber.domain, chamber.resolution, chamber.scene};
    fluid.world.reach(static_cast<double>(seconds));
    const auto speeds = fluid.stored(simulation_quantity_velocity) | std::views::transform([](const auto& held) static { return std::hypot(held[0], held[1], held[2]); });
    CHECK(std::ranges::max(speeds) < 0.005F);
    CHECK_THAT(summed(fluid.values(simulation_quantity_temperature)) / std::pow(static_cast<double>(chamber.cells), 3.0), WithinRel(static_cast<double>(air.temperature + 170.0F * seconds), 0.005));
}

TEST_CASE_METHOD(Library, "a source smaller than a cell gives its whole amount wherever it stands", "[native][gpu][simulation]") {
    constexpr auto density = 50.0F;
    constexpr auto rate = 10.0F;
    const auto supply = GENERATE(simulation_supply_added, simulation_supply_total);
    const auto radius = GENERATE(0.004F, 0.015F, 0.035F);
    const auto shift = GENERATE(0.0F, 0.005F, 0.01F);
    const auto content = 4.0 / 3.0 * std::numbers::pi * std::pow(static_cast<double>(radius), 3.0);
    Chamber chamber{16U, 0.02F, simulation_side_closed, Chamber::frame};
    const auto [x, y, z] = chamber.middle();
    chamber.sources[0].shape = ball({.x = x + shift, .y = y + shift, .z = z + shift}, radius);
    chamber.sources[0].supply = supply;
    chamber.sources[0].matter = {.smoke = density, .color = {1.0F, 1.0F, 1.0F}};
    chamber.sources[0].rates = {.smoke = supply == simulation_supply_total ? static_cast<float>(content) * rate : rate};
    chamber.sources[0].active = {0.0F, 6.0F * Chamber::frame};
    chamber.scene.sources.count = 1U;
    const Fluid fluid{*this, chamber.clock, chamber.domain, chamber.resolution, chamber.scene};
    fluid.world.reach(static_cast<double>(6.0F * Chamber::frame));
    CHECK_THAT(summed(fluid.values(simulation_quantity_smoke)) * chamber.volume(), WithinRel(content * static_cast<double>(density * rate * 6.0F * Chamber::frame), 0.06));
}

TEST_CASE_METHOD(Library, "a wall thinner than a cell keeps what is on one side of it there", "[native][gpu][simulation]") {
    const auto shift = GENERATE(0.0F, 0.005F, 0.01F);
    Chamber chamber{16U, 0.02F, simulation_side_closed, Chamber::frame};
    const auto [x, y, z] = chamber.middle();
    const std::array walls{simulation_body{.shape = {.center = {.x = x + shift, .y = y, .z = z}, .extent = {.x = 0.002F, .y = chamber.side, .z = chamber.side}}}};
    chamber.sources[0].shape = {.center = {.x = 0.25F * x, .y = y, .z = z}, .extent = {.x = 0.25F * x, .y = chamber.side, .z = chamber.side}};
    chamber.sources[0].matter = {.smoke = 1e-3F, .color = {1.0F, 1.0F, 1.0F}};
    chamber.sources[0].rates = {.smoke = 1e6F};
    chamber.sources[0].active = {0.0F, Chamber::frame};
    chamber.sources[1].shape = ball({.x = 0.5F * x, .y = 0.5F * y, .z = z}, 0.05F);
    chamber.sources[1].velocity = {.x = 1.0F, .y = 0.0F, .z = 0.0F};
    chamber.sources[1].push = 50.0F;
    chamber.sources[1].active = {0.0F, Chamber::forever};
    chamber.scene.bodies = {.first = walls.data(), .count = static_cast<std::uint32_t>(walls.size())};
    const Fluid fluid{*this, chamber.clock, chamber.domain, chamber.resolution, chamber.scene};
    fluid.world.reach(1.0);
    const auto smoke = fluid.values(simulation_quantity_smoke);
    const auto beyond = std::views::indices(smoke.size())
                        | std::views::filter([&](std::size_t cell) { return cell % chamber.cells >= chamber.cells / 2U + 2U; })
                        | std::views::transform([&](std::size_t cell) { return static_cast<double>(smoke[cell]); });
    REQUIRE(summed(smoke) > 0.0);
    CHECK(std::ranges::fold_left(beyond, 0.0, std::plus{}) / summed(smoke) < 1e-6);
}

TEST_CASE_METHOD(Library, "a warm wall warms what stands beside it and nothing at the far side of a closed box", "[native][gpu][simulation]") {
    constexpr auto cell = 0.02F;
    constexpr auto across = 32UZ;
    constexpr auto up = 16UZ;
    simulation_body wall{};
    wall.shape = {.center = {.x = cell, .y = 0.08F, .z = 0.5F * cell}, .extent = {.x = cell, .y = 0.08F, .z = 0.5F * cell}};
    wall.temperature = 900.0F;
    wall.warming = 20.0F;
    simulation_fluid_scene scene{};
    scene.air = air;
    scene.bodies = {.first = &wall, .count = 1U};
    const simulation_domain sealed{.size = {.x = 0.32F, .y = 0.16F, .z = cell}, .lower = {}, .upper = {}};
    const simulation_resolution resolution{.cell = cell, .refinement = 2U, .courant = 2.0F, .steps = 4U, .cycles = 4U, .solver = simulation_solver_multigrid};
    const Fluid fluid{*this, {.frame = 1.0 / 60.0, .history = 0U}, sealed, resolution, scene};
    fluid.world.reach(0.1);
    const auto temperature = fluid.values(simulation_quantity_temperature);
    REQUIRE(temperature.size() == across * up);
    const auto column = [&](std::size_t place) { return std::views::indices(up) | std::views::transform([&, place](std::size_t row) { return temperature[place + across * row] - air.temperature; }); };
    CHECK(std::ranges::min(column(4U)) > 50.0F);
    CHECK_THAT(std::ranges::max(column(across - 1U)), WithinAbs(0.0, 1.0));
}

TEST_CASE_METHOD(Library, "a body that moves through smoke in a closed box takes none of it away", "[native][gpu][simulation]") {
    constexpr auto speed = 0.3F;
    Chamber chamber{24U, 0.02F, simulation_side_closed, Chamber::frame};
    const auto [x, y, z] = chamber.middle();
    chamber.sources[0].shape = chamber.whole();
    chamber.sources[0].matter = {.smoke = 1e-3F, .color = {1.0F, 1.0F, 1.0F}};
    chamber.sources[0].rates = {.smoke = 1e6F};
    chamber.sources[0].active = {0.0F, Chamber::frame};
    chamber.scene.sources.count = 1U;
    chamber.scene.bodies.count = 1U;
    const auto placed = [&](std::size_t frame) {
        return simulation_body{.shape = ball({.x = 0.14F + speed * static_cast<float>(frame) * Chamber::frame, .y = y, .z = z}, 0.07F), .velocity = {.x = speed, .y = 0.0F, .z = 0.0F}};
    };
    auto body = placed(0U);
    chamber.scene.bodies.first = &body;
    const Fluid fluid{*this, chamber.clock, chamber.domain, chamber.resolution, chamber.scene};
    const auto mass = [&] { return summed(fluid.values(simulation_quantity_smoke)); };
    fluid.world.reach(static_cast<double>(Chamber::frame));
    const auto before = mass();
    std::ranges::for_each(std::views::iota(1UZ, 40UZ), [&](std::size_t frame) {
        body = placed(frame);
        fluid.edit(chamber.scene);
        fluid.world.reach(static_cast<double>(Chamber::frame) * static_cast<double>(frame + 1U));
    });
    CHECK_THAT(mass(), WithinRel(before, 0.02));
}

TEST_CASE_METHOD(Library, "a burner gives the heat of its fuel on coarse and fine cells, in a flame of one height", "[native][gpu][simulation]") {
    constexpr auto mass_rate = 0.12F;
    constexpr auto radius = 0.05F;
    auto fuel = gas;
    fuel.gas_absorption = 0.5F;
    fuel.mixing = 1.0F;
    const auto burning = [&](std::size_t cells) {
        const auto cell = 0.64F / static_cast<float>(cells);
        const simulation_domain hearth{
            .size = {.x = 0.64F, .y = 1.28F, .z = 0.64F},
            .lower = {simulation_side_open, simulation_side_closed, simulation_side_open},
            .upper = {simulation_side_open, simulation_side_open, simulation_side_open}
        };
        std::array<simulation_fluid_source, 2> sources{};
        sources[0].shape = ball({.x = 0.32F, .y = 0.06F, .z = 0.32F}, radius);
        sources[0].supply = simulation_supply_added;
        sources[0].matter = {.fuel = 1.0F};
        sources[0].rates = {.fuel = mass_rate};
        sources[0].active = {0.0F, Chamber::forever};
        sources[1].shape = sources[0].shape;
        sources[1].matter = {.temperature = 1200.0F};
        sources[1].rates = {.temperature = 20.0F};
        sources[1].active = {0.0F, Chamber::forever};
        simulation_fluid_scene scene{};
        scene.fluid.gravity = {.x = 0.0F, .y = -9.81F, .z = 0.0F};
        scene.fluid.buoyancy = 1.0F;
        scene.fluid.sharpness = 1.0F;
        scene.air = air;
        scene.sources = {.first = sources.data(), .count = static_cast<std::uint32_t>(sources.size())};
        scene.fuel = fuel;
        const simulation_resolution resolution{.cell = cell, .refinement = 1U, .courant = 2.0F, .steps = 32U, .cycles = 4U, .solver = simulation_solver_automatic};
        const Fluid fluid{*this, {.frame = 1.0 / 60.0, .history = 0U}, hearth, resolution, scene};
        std::vector<double> rows(2U * cells);
        std::ranges::for_each(std::views::iota(60, 120), [&](int frame) {
            fluid.world.reach(static_cast<double>(frame) / 60.0);
            const auto heat = fluid.values(simulation_quantity_heat);
            std::ranges::for_each(
                std::views::indices(heat.size()), [&](std::size_t at) { rows[at / cells % (2U * cells)] += static_cast<double>(heat[at]) * std::pow(static_cast<double>(cell), 3.0) / 60.0; });
        });
        const auto watts = std::ranges::fold_left(rows, 0.0, std::plus{});
        std::vector<double> through(rows.size());
        std::inclusive_scan(rows.begin(), rows.end(), through.begin());
        const auto row = std::ranges::distance(through.begin(), std::ranges::lower_bound(through, 0.9 * watts));
        return std::array{watts, static_cast<double>(row + 1) * static_cast<double>(cell)};
    };
    const auto stated = 4.0 / 3.0 * std::numbers::pi * std::pow(static_cast<double>(radius), 3.0) * static_cast<double>(air.density * mass_rate * fuel.heat);
    const auto [coarse_heat, coarse_height] = burning(24U);
    const auto [fine_heat, fine_height] = burning(48U);
    CHECK_THAT(coarse_heat, WithinRel(stated, 0.15));
    CHECK_THAT(fine_heat, WithinRel(stated, 0.15));
    CHECK_THAT(coarse_height, WithinRel(fine_height, 0.3));
}

TEST_CASE_METHOD(Library, "a result fed back as a source lands on the cells it came from", "[native][gpu][simulation]") {
    constexpr packed_float3 corner{.x = 3.0F, .y = -1.0F, .z = 0.5F};
    Chamber chamber{16U, 0.02F, simulation_side_closed, Chamber::frame};
    chamber.domain.origin = corner;
    const packed_float3 place{.x = corner.x + 0.11F, .y = corner.y + 0.19F, .z = corner.z + 0.15F};
    chamber.sources[0].shape = ball(place, 0.05F);
    chamber.sources[0].matter = {.smoke = 1e-3F, .color = {1.0F, 1.0F, 1.0F}};
    chamber.sources[0].rates = {.smoke = 1e6F};
    chamber.sources[0].active = {0.0F, Chamber::frame};
    chamber.scene.sources.count = 1U;
    const Fluid first{*this, chamber.clock, chamber.domain, chamber.resolution, chamber.scene};
    first.world.reach(static_cast<double>(Chamber::frame));
    const auto frame = first.world.frame();
    const field_picture smoke = first.volume(frame.get(), simulation_quantity_smoke);
    const field_node field{.type = field_kind_picture, .record = &smoke};
    const std::array follows{field_control{
        .field = 1U,
        .lane = field_lane_x,
        .offset = offsetof(simulation_fluid_source, matter.smoke),
        .lanes = 1U,
        .scalar = parameter_scalar_float32,
        .rows = offsetof(simulation_fluid_scene, sources) + 1U
    }};
    chamber.sources[0].shape = {
        .center = {.x = corner.x + 0.5F * chamber.side, .y = corner.y + 0.5F * chamber.side, .z = corner.z + 0.5F * chamber.side}, .extent = {.x = chamber.side, .y = chamber.side, .z = chamber.side}
    };
    chamber.sources[0].matter.smoke = 0.0F;
    chamber.scene.follows = {.fields = &field, .field_count = 1U, .controls = follows.data(), .control_count = follows.size()};
    const Fluid second{*this, chamber.clock, chamber.domain, chamber.resolution, chamber.scene};
    second.world.reach(static_cast<double>(Chamber::frame));
    const auto stated = first.values(simulation_quantity_smoke);
    const auto found = second.values(simulation_quantity_smoke);
    REQUIRE(std::ranges::max(stated) > 5e-4F);
    CHECK(std::ranges::max(std::views::zip_transform([](float one, float other) static { return std::abs(one - other); }, stated, found)) < 5e-6F);
}

TEST_CASE_METHOD(Library, "a picture lies on the box of a source as it is seen, and gives its shape and its color", "[native][gpu][simulation]") {
    constexpr auto cells = 32UZ;
    constexpr auto side = 0.32F;
    std::vector<std::array<float, 4>> texels(4UZ);
    texels[0] = {1.0F, 0.0F, 0.0F, 1.0F};
    const auto picture = texture(2U, 2U, MTLPixelFormatRGBA32Float, std::as_bytes(std::span{texels}));
    const field_picture drawn{
        .picture = {.texture = (__bridge void*)picture, .content = field_picture_content_data, .form = field_picture_form_single, .slot = 0U}, .sampling = field_sampling_nearest
    };
    const field_node field{.type = field_kind_picture, .record = &drawn};
    const std::array follows{field_control{
        .field = 1U,
        .lane = field_lane_each,
        .offset = offsetof(simulation_fluid_source, matter.color),
        .lanes = 3U,
        .scalar = parameter_scalar_float32,
        .rows = offsetof(simulation_fluid_scene, sources) + 1U
    }};
    simulation_fluid_source ink{};
    ink.shape = {.field = 1U, .lane = field_lane_w, .center = {.x = 0.5F * side, .y = 0.5F * side, .z = 0.005F}, .extent = {.x = 0.5F * side, .y = 0.5F * side, .z = 0.01F}};
    ink.matter = {.smoke = 1.0F, .color = {1.0F, 1.0F, 1.0F}};
    ink.rates = {.smoke = 1e6F};
    ink.active = {0.0F, 1.0F};
    simulation_fluid_scene scene{};
    scene.air = {.temperature = 293.0F, .density = 1000.0F, .oxygen = 0.0F, .expansion = 2e-4F};
    scene.sources = {.first = &ink, .count = 1U};
    scene.follows = {.fields = &field, .field_count = 1U, .controls = follows.data(), .control_count = follows.size()};
    const simulation_domain page{.size = {.x = side, .y = side, .z = 0.01F}, .lower = {}, .upper = {}};
    const simulation_resolution resolution{.cell = side / float{cells}, .refinement = 1U, .courant = 2.0F, .steps = 4U, .cycles = 1U, .solver = simulation_solver_transform};
    const Fluid fluid{*this, {.frame = 1.0 / 60.0, .history = 0U}, page, resolution, scene};
    fluid.world.reach(1.0 / 60.0);
    const auto smoke = fluid.values(simulation_quantity_smoke);
    const auto color = fluid.stored(simulation_quantity_color);
    const auto at = [&](std::size_t x, std::size_t y) { return x + cells * y; };
    CHECK_THAT(smoke[at(8U, 24U)], WithinRel(1.0F, 0.01F));
    CHECK_THAT(smoke[at(24U, 24U)] + smoke[at(8U, 8U)] + smoke[at(24U, 8U)], WithinAbs(0.0, 1e-3));
    CHECK_THAT(color[at(8U, 24U)][0], WithinRel(color[at(8U, 24U)][3], 0.01F));
    CHECK_THAT(color[at(8U, 24U)][1], WithinAbs(0.0, 1e-3));
}

}
