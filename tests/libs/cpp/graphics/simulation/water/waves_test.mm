#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <cmath>
#include <cstddef>
#include <memory>
#include <numbers>
#include <ranges>
#include <vector>

#include "../library.hpp"
#include "graphics/simulation/waves.h"

namespace {

using Catch::Matchers::RangeEquals;
using test::simulation::done;
using test::simulation::Library;
using test::simulation::made;
using test::simulation::World;

// --- [FIXTURES] ------------------------------------------------------------------------

struct Pond {
    static constexpr auto cells = 32UZ;
    static constexpr auto cell = 1.0F / float{cells};

    World world;
    std::unique_ptr<simulation_waves, void (*)(simulation_waves*)> waves;

    Pond(const Library& library, simulation_side side, const simulation_wave_scene& scene)
        : world{library, {.frame = 1.0 / 60.0, .history = 1ULL << 26U}}, waves{[&] {
              const simulation_domain water{.size = {.x = 1.0F, .y = 1.0F, .z = cell}, .lower = {side, side, simulation_side_closed}, .upper = {side, side, simulation_side_closed}};
              return made(simulation_waves_create, simulation_waves_destroy, world.held.get(), &water, cell, &scene);
          }()} {}

    auto heights(double time) const -> std::vector<float> {
        world.reach(time);
        return world.stored(simulation_waves_field_read, waves.get(), simulation_wave_quantity_slope)
               | std::views::transform([](const auto& lanes) static { return lanes[0]; })
               | std::ranges::to<std::vector>();
    }
};

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(Library, "a swell raised from a picture of any size swings between closed sides at its speed, and leaves through open ones", "[native][gpu][simulation]") {
    constexpr auto moment = 2.25;
    const auto [side, left, margin] = GENERATE(table<simulation_side, double, double>({{simulation_side_closed, std::numbers::sqrt2 / 2.0, 0.03}, {simulation_side_open, 0.0, 0.1}}));
    const auto swell = [](double x) static { return std::cos(std::numbers::pi * x); };
    const auto raised = filled(64U, 1U, [&](NSUInteger column, NSUInteger) { return static_cast<float>(swell((static_cast<double>(column) + 0.5) / 64.0)); }, {.volume = true});
    const auto expected = std::views::indices(Pond::cells * Pond::cells)
                          | std::views::transform([&](std::size_t at) { return left * swell((static_cast<double>(at % Pond::cells) + 0.5) / double{Pond::cells}); })
                          | std::ranges::to<std::vector>();
    CHECK_THAT(Pond(*this, side, {.speed = 1.0F, .absorption = 0.1F, .raised = raised}).heights(moment),
        RangeEquals(expected, [&](float found, double stated) { return std::abs(double{found} - stated) < margin; }));
}

TEST_CASE_METHOD(Library, "heights an edit raises hold from there on, though another edit at the same frame names none", "[native][gpu][simulation]") {
    const auto level = [&](float height) { return filled(3U, 3U, [&](NSUInteger, NSUInteger) { return height; }, {.volume = true}); };
    const auto low = level(0.25F);
    const auto high = level(0.5F);
    simulation_wave_scene scene{.speed = 1.0F, .raised = low};
    const Pond pond{*this, simulation_side_closed, scene};
    CHECK(pond.heights(0.5).front() == 0.25F);
    scene.raised = high;
    done(simulation_waves_edit, pond.waves.get(), &scene);
    scene.raised = nil;
    done(simulation_waves_edit, pond.waves.get(), &scene);
    CHECK(pond.heights(1.0).front() == 0.5F);
    CHECK(pond.heights(0.25).front() == 0.25F);
}

}
