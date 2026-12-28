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
#include <functional>
#include <ranges>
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
    filled.shape = {.kind = simulation_shape_kind_solid, .center = {.x = 0.1F, .y = 0.1F, .z = 0.1F}, .extent = {.x = 1.0F, .y = 1.0F, .z = 1.0F}};
    filled.matter = {.temperature = air.temperature + preheat, .fuel = share};
    filled.rates = {.temperature = 1e4F, .fuel = 1e4F};
    filled.active = {0.0F, 1.0F / 120.0F};
    simulation_fluid_scene scene{};
    scene.air = air;
    scene.sources = &filled;
    scene.source_count = 1U;
    scene.fuel = &gas;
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
        scene.sources = sources.data();
        scene.source_count = sources.size();
    }

    auto middle() const -> packed_float3 { return {.x = 0.5F * side, .y = 0.5F * side, .z = 0.5F * side}; }

    auto whole() const -> simulation_shape { return {.kind = simulation_shape_kind_solid, .center = middle(), .extent = {.x = side, .y = side, .z = side}}; }

    auto central() const -> std::size_t { return cells / 2U * (1U + cells * (1U + cells)); }
};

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
    chamber.scene.source_count = 0U;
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
    const auto mass = [&] { return std::ranges::fold_left(fluid.values(simulation_quantity_smoke), 0.0, std::plus{}); };
    fluid.world.reach(static_cast<double>(Chamber::frame));
    const auto before = mass();
    fluid.world.reach(0.25);
    REQUIRE(std::ranges::max(fluid.values(simulation_quantity_temperature)) > 800.0F);
    CHECK_THAT(mass(), WithinRel(before, 0.002));
}

}
