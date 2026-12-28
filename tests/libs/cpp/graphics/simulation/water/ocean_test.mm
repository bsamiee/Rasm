#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <numbers>
#include <ranges>
#include <span>
#include <vector>

#include "../library.hpp"
#include "graphics/simulation/water/ocean.h"

namespace {

using Catch::Matchers::WithinAbs;
using Catch::Matchers::WithinRel;
using test::simulation::done;
using test::simulation::Library;
using test::simulation::made;
using test::simulation::World;

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr auto side = 32U;

auto blown(float speed) -> simulation_ocean_sea {
    return {
        .wind = {.velocity = {speed, 0.0F, 0.0F}},
        .fetch = 2e5F,
        .depth = 80.0F,
        .peak_enhancement = 3.3F,
        .narrowness = 1.0F,
        .opposing = 1.0F,
        .tension = 0.073F,
        .choppiness = 0.9F,
        .shortest = 0.05F,
        .seed = 1U
    };
}

auto summed(const std::vector<std::array<float, 4>>& texels, std::size_t lane, double power = 1.0) -> double {
    return std::ranges::fold_left(texels | std::views::transform([&](const auto& texel) { return std::pow(double{texel[lane]}, power); }), 0.0, std::plus{});
}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("the slowest ripple of clean water runs at 0.23 m/s and is 17 mm long", "[simulation]") {
    const auto speed = [](double length) static {
        const auto wave = static_cast<float>(2.0 * std::numbers::pi / length);
        return double{simulation_ocean_pulse_of(wave, 100.0F, 7.3e-5F).omega} / double{wave};
    };
    CHECK_THAT(speed(0.017), WithinRel(0.231, 0.01));
    CHECK(speed(0.012) > speed(0.017));
    CHECK(speed(0.025) > speed(0.017));
}

TEST_CASE("every band of a sea laid on a tile repeats a whole number of times over it", "[simulation]") {
    auto sea = blown(8.0F);
    sea.tile = 12.0F;
    const auto bands = simulation_ocean_bands(&sea, side);
    REQUIRE(bands.count > 1U);
    CHECK(std::ranges::all_of(std::span{bands.sizes}.first(bands.count), [&](float size) { return std::abs(std::remainder(sea.tile / size, 1.0F)) < 1e-4F; }));
}

TEST_CASE_METHOD(Library, "a wind that has blown long enough raises the sea measured under it", "[native][gpu][simulation]") {
    constexpr auto draws = 6U;
    const auto variances = std::views::indices(draws) | std::views::transform([&](std::uint32_t seed) {
        auto grown = blown(5.0F);
        grown.fetch = 1e7F;
        grown.seed = seed;
        const World world{*this, {.frame = 1.0 / 60.0, .history = 0U}};
        const auto ocean = made(simulation_ocean_create, simulation_ocean_destroy, world.held.get(), &grown, side);
        world.reach(1.0);
        const auto frame = world.frame();
        simulation_ocean_planes planes{};
        done(simulation_ocean_planes_read, ocean.get(), frame.get(), &planes);
        return std::ranges::fold_left(std::views::indices(planes.bands.count), 0.0, [&](double sum, std::uint32_t band) {
            return sum + summed(read(planes.waves, NSUInteger{effect_water_band_planes} * band), 1UZ, 2.0) / double{side * side};
        });
    });
    const auto highest_third = 4.0 * std::sqrt(std::ranges::fold_left(variances, 0.0, std::plus{}) / draws);
    CHECK_THAT(highest_third, WithinAbs(0.6, 0.1));
}

TEST_CASE_METHOD(Library, "foam that drifts is the same played to and returned to, across a cut of its half life, and halves in it once the sea is still", "[native][gpu][simulation]") {
    const World world{*this, {.frame = 1.0 / 60.0, .history = 0U}};
    auto sea = blown(12.0F);
    const auto ocean = made(simulation_ocean_create, simulation_ocean_destroy, world.held.get(), &sea, side);
    simulation_foam_scene scene{.ocean = ocean.get(), .foam = {.window = {.size = 60.0F, .rings = 2U}, .breaking = {0.05F, 0.4F}, .drift = {0.7F, -0.3F}, .half_life = 0.25F}};
    const auto foams = made(simulation_foams_create, simulation_foams_destroy, world.held.get(), &scene, 64U);
    const auto age_at = [&](double time) {
        world.reach(time);
        const auto frame = world.frame();
        simulation_foam_planes planes{};
        done(simulation_foams_planes_read, foams.get(), frame.get(), &planes);
        return read(planes.age);
    };
    const auto covered = [](const std::vector<std::array<float, 4>>& ages) static {
        const auto share = [](const auto& age) static { return double{effect_water_foam_share(static_cast<std::uint32_t>(age[0]))}; };
        return std::ranges::fold_left(ages | std::views::transform(share), 0.0, std::plus{});
    };
    std::ranges::for_each(std::views::indices(24U), [&](std::uint32_t hop) { world.reach(hop / 6.0); });
    const auto played = age_at(4.0);
    REQUIRE(covered(played) > 1.0);
    CHECK(age_at(6.0) != played);
    CHECK(age_at(4.0) == played);

    scene.foam.half_life = 0.05F;
    done(simulation_foams_edit, foams.get(), &scene);
    const auto cut = age_at(4.05);
    CHECK(age_at(6.0) != cut);
    CHECK(age_at(4.05) == cut);

    scene.foam.drift = {};
    sea.wind.velocity = {};
    done(simulation_foams_edit, foams.get(), &scene);
    done(simulation_ocean_edit, ocean.get(), &sea);
    const auto still = covered(age_at(4.1));
    CHECK_THAT(covered(age_at(4.15)), WithinRel(0.5 * still, 0.02));
}

}
