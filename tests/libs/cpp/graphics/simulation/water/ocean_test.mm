#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <memory>
#include <numbers>
#include <ranges>
#include <utility>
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

struct Sea {
    static constexpr auto side = 32U;
    static constexpr simulation_ocean_sea breezy{
        .wind = {.velocity = {.x = 8.0F, .y = 0.0F, .z = 0.0F}},
        .fetch = 1e5F,
        .depth = 200.0F,
        .peak_enhancement = 3.3F,
        .narrowness = 1.0F,
        .opposing = 1.0F,
        .tension = 0.073F,
        .choppiness = 1.0F,
        .shortest = 0.5F,
        .seed = 7U
    };

    World world;
    std::unique_ptr<simulation_ocean, std::constant_wrapper<simulation_ocean_destroy>> held;

    explicit Sea(const Library& library, const simulation_ocean_sea& stated = breezy)
        : world{library, {.frame = 1.0 / 60.0, .history = 0U}},
          held{made<simulation_ocean, simulation_ocean_destroy>([&](auto value, auto error) { return simulation_ocean_create(world.held.get(), &stated, side, value, error); })} {}

    auto planes(const simulation_frame* frame) const -> simulation_ocean_planes {
        simulation_ocean_planes planes{};
        done([&](void** error) { return simulation_ocean_planes_read(held.get(), frame, &planes, error); });
        return planes;
    }
};

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(Library, "a sea shows the same waves at a time however far the world came", "[native][gpu][simulation]") {
    const Sea sea{*this};
    const auto at = [&](double time) {
        sea.world.reach(time);
        const auto frame = sea.world.frame();
        const auto planes = sea.planes(frame.get());
        CHECK(planes.time == simulation_frame_time_read(frame.get()));
        CHECK(planes.waves.arrayLength == NSUInteger{effect_water_band_planes} * planes.bands.count);
        CHECK(planes.motion.arrayLength == planes.bands.count);
        return std::pair{read(planes.waves), read(planes.motion)};
    };
    const auto first = at(2.0);
    CHECK(at(2.0 + 1.0 / 60.0) != first);
    CHECK(at(50.0) != first);
    CHECK(at(2.0) == first);
}

TEST_CASE_METHOD(Library, "a sea refused at an edit goes on as it was", "[native][gpu][simulation]") {
    const Sea sea{*this};
    const auto refused = GENERATE(
        as<void (*)(simulation_ocean_sea&)>{},
        [](simulation_ocean_sea& stated) static { stated.fetch = 0.0F; },
        [](simulation_ocean_sea& stated) static { stated.swell_count = simulation_ocean_most_swells + 1U; });
    auto stated = Sea::breezy;
    refused(stated);
    CHECK(simulation_ocean_edit(sea.held.get(), &stated, nullptr) == scheduling_status_invalid);
    sea.world.reach(1.0);
    CHECK(sea.planes(sea.world.frame().get()).bands.count == simulation_ocean_bands(&Sea::breezy, Sea::side).count);
}

TEST_CASE_METHOD(Library, "a wind that has blown long enough raises the sea measured under it", "[native][gpu][simulation]") {
    constexpr auto draws = 6U;
    const auto variances = std::views::indices(draws) | std::views::transform([&](std::uint32_t seed) {
        auto grown = Sea::breezy;
        grown.wind.velocity = {5.0F, 0.0F, 0.0F};
        grown.fetch = 1e7F;
        grown.seed = seed;
        const Sea sea{*this, grown};
        sea.world.reach(1.0);
        const auto frame = sea.world.frame();
        const auto planes = sea.planes(frame.get());
        return std::ranges::fold_left(std::views::indices(planes.bands.count), 0.0, [&](double held, std::uint32_t band) {
            const auto raised = read(planes.waves, NSUInteger{effect_water_band_planes} * band);
            const auto squares = raised | std::views::transform([](const std::array<float, 4>& texel) static { return std::pow(double{texel[1]}, 2.0); });
            return held + std::ranges::fold_left(squares, 0.0, std::plus{}) / static_cast<double>(raised.size());
        });
    });
    const auto highest_third = 4.0 * std::sqrt(std::ranges::fold_left(variances, 0.0, std::plus{}) / draws);
    CHECK_THAT(highest_third, WithinAbs(0.6, 0.1));
}

TEST_CASE("the slowest ripple of clean water runs at 0.23 m/s and is 17 mm long", "[simulation]") {
    const auto speed = [](double length) static {
        const auto wave = static_cast<float>(2.0 * std::numbers::pi / length);
        return double{simulation_ocean_pulse_of(wave, 100.0F, 7.3e-5F).omega} / double{wave};
    };
    CHECK_THAT(speed(0.017), WithinRel(0.231, 0.01));
    CHECK(speed(0.012) > speed(0.017));
    CHECK(speed(0.025) > speed(0.017));
}

TEST_CASE("the slopes of a sea are those Cox and Munk measured, whatever share its relief holds", "[simulation]") {
    const auto speed = GENERATE(8.0F, 14.0F);
    const auto shortest = GENERATE(0.05F, 5.0F);
    CAPTURE(speed, shortest);
    auto sea = Sea::breezy;
    sea.wind.velocity = {speed, 0.0F, 0.0F};
    sea.shortest = shortest;
    const auto bands = simulation_ocean_bands(&sea, 128U);
    const auto total =
        std::ranges::fold_left(bands.slopes, double{bands.finer.x} + double{bands.finer.y}, [](double held, const packed_float3& slopes) static { return held + double{slopes.x} + double{slopes.y}; });
    CHECK_THAT(total, WithinRel(0.003 + 0.00512 * double{speed}, 0.1));
}

TEST_CASE_METHOD(Library, "foam outlives the crest that made it, and is the same at a time reached from before and from after", "[native][gpu][simulation]") {
    constexpr auto cells = 64U;
    const Sea sea{*this};
    const auto foamed = [&](float half_life) {
        const simulation_foam_scene scene{.ocean = sea.held.get(), .foam = {.window = {.size = 60.0F, .rings = 2U}, .breaking = {0.05F, 0.4F}, .drift = {0.5F, 0.0F}, .half_life = half_life}};
        return made<simulation_foams, simulation_foams_destroy>([&](auto value, auto error) { return simulation_foams_create(sea.world.held.get(), &scene, cells, value, error); });
    };
    const auto lasting = foamed(0.25F);
    const auto fleeting = foamed(0.0F);
    const auto cover_at = [&](double time, const simulation_foams& foams) {
        sea.world.reach(time);
        const auto frame = sea.world.frame();
        simulation_foam_planes planes{};
        done([&](void** error) { return simulation_foams_planes_read(&foams, frame.get(), &planes, error); });
        return read(planes.cover);
    };
    const auto covered = [](const std::vector<std::array<float, 4>>& cover) static {
        return std::ranges::fold_left(cover, 0.0, [](double held, const std::array<float, 4>& texel) static { return held + double{texel[0]}; });
    };
    const auto first = cover_at(4.0, *lasting);
    CHECK(covered(first) > covered(cover_at(4.0, *fleeting)));
    CHECK(cover_at(6.0, *lasting) != first);
    CHECK(cover_at(4.0, *lasting) == first);
}

}
