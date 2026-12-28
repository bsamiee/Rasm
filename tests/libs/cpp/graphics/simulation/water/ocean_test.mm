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
    auto sea = simulation_ocean_sea_breeze;
    sea.wind.velocity = {speed, 0.0F, 0.0F};
    return sea;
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

TEST_CASE_METHOD(Library, "foam is the same at a time reached from before and from after, and halves in its half life once the sea is still", "[native][gpu][simulation]") {
    const World world{*this, {.frame = 1.0 / 60.0, .history = 0U}};
    auto sea = blown(12.0F);
    const auto ocean = made(simulation_ocean_create, simulation_ocean_destroy, world.held.get(), &sea, side);
    const simulation_foam_scene scene{.ocean = ocean.get(), .foam = {.window = {.size = 60.0F, .rings = 1U}, .breaking = {0.05F, 0.4F}, .half_life = 0.25F}};
    const auto foams = made(simulation_foams_create, simulation_foams_destroy, world.held.get(), &scene, 64U);
    const auto cover_at = [&](double time) {
        world.reach(time);
        const auto frame = world.frame();
        simulation_foam_planes planes{};
        done(simulation_foams_planes_read, foams.get(), frame.get(), &planes);
        return read(planes.cover);
    };
    const auto first = cover_at(4.0);
    REQUIRE(summed(first, 0UZ) > 1.0);
    CHECK(cover_at(6.0) != first);
    CHECK(cover_at(4.0) == first);
    sea.wind.velocity = {};
    done(simulation_ocean_edit, ocean.get(), &sea);
    CHECK_THAT(summed(cover_at(4.25), 0UZ), WithinRel(0.5 * summed(first, 0UZ), 0.02));
}

}
