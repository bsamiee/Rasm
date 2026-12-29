#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <numbers>
#include <ranges>
#include <vector>

#include "graphics/simulation/library.hxx"
#include "graphics/simulation/water/ocean.h"
#include "metal/operation.hxx"

namespace {

using Catch::Matchers::WithinAbs;
using Catch::Matchers::WithinRel;
using test::metal::done;
using test::simulation::frame_step;
using test::simulation::Library;
using test::simulation::summed;
using test::simulation::World;

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr auto side = 32U;

auto blown(float speed, float fetch = 2e5F, std::uint32_t seed = 1U) -> simulation_ocean_sea {
    return {
        .wind = {.velocity = {.x = speed}},
        .fetch = fetch,
        .depth = 80.0F,
        .peak_enhancement = 3.3F,
        .narrowness = 1.0F,
        .opposing = 1.0F,
        .tension = 0.073F,
        .choppiness = 0.9F,
        .shortest = 0.05F,
        .seed = seed
    };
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

TEST_CASE_METHOD(Library, "a wind that has blown long enough raises the sea measured under it", "[native][gpu][simulation]") {
    constexpr auto draws = 6U;
    const auto variances = std::views::indices(draws) | std::views::transform([&](std::uint32_t seed) {
        const auto grown = blown(5.0F, 1e7F, seed);
        const World world{*this};
        const auto ocean = world.create<simulation_ocean, simulation_ocean_destroy>(simulation_ocean_create, &grown, side);
        world.reach(1.0);
        const auto shown = world.frame();
        const auto planes = World::read_at<simulation_ocean_planes>(simulation_ocean_planes_read, ocean, *shown);
        const auto energy = [&](std::uint32_t band) {
            return summed(read(planes.waves, NSUInteger{effect_water_band_planes} * band) | std::views::transform([](const auto& texel) static { return double{texel[1]} * double{texel[1]}; }))
                   / double{side * side};
        };
        return summed(std::views::indices(planes.bands.count) | std::views::transform(energy));
    });
    const auto highest_third = 4.0 * std::sqrt(summed(variances) / draws);
    CHECK_THAT(highest_third, WithinAbs(0.6, 0.1));
}

TEST_CASE_METHOD(Library, "foam that drifts is the same played to and returned to, across a cut of its half life, and halves in it once the sea is still", "[native][gpu][simulation]") {
    const World world{*this, {.frame = frame_step, .history = 1ULL << 22U}};
    auto sea = blown(12.0F);
    const auto ocean = world.create<simulation_ocean, simulation_ocean_destroy>(simulation_ocean_create, &sea, side);
    simulation_foam_scene scene{.ocean = ocean.get(), .foam = {.window = {.size = 60.0F, .rings = 2U}, .breaking = {0.05F, 0.4F}, .drift = {0.7F, -0.3F}, .half_life = 0.25F}};
    const auto foams = world.create<simulation_foams, simulation_foams_destroy>(simulation_foams_create, &scene, 64U);
    const auto age_at = [&](double time) {
        world.reach(time);
        const auto shown = world.frame();
        return read(World::read_at<simulation_foam_planes>(simulation_foams_planes_read, foams, *shown).age);
    };
    const auto covered = [](const std::vector<std::array<float, 4>>& ages) static {
        return summed(ages | std::views::transform([](const auto& age) static { return double{effect_water_foam_share(static_cast<std::uint32_t>(age[0]))}; }));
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
