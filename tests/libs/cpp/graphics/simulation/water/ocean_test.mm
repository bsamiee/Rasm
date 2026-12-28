#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <memory>

#include "../library.hpp"
#include "graphics/simulation/water/ocean.h"

namespace {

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

    explicit Sea(const Library& library)
        : world{library, {.frame = 1.0 / 60.0, .history = 0U}},
          held{made<simulation_ocean, simulation_ocean_destroy>([this](auto value, auto error) { return simulation_ocean_create(world.held.get(), &breezy, side, value, error); })} {}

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

}
