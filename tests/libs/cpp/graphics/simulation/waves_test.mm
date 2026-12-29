#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <cmath>
#include <cstddef>
#include <numbers>
#include <ranges>
#include <span>
#include <vector>

#include "graphics/simulation/waves.h"
#include "library.hxx"

namespace {

using Catch::Matchers::RangeEquals;
using test::simulation::frame_step;
using test::simulation::Library;
using test::simulation::World;

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(Library, "a swell raised from a picture of any size swings between closed sides at its speed, and leaves through open ones", "[native][gpu][simulation]") {
    constexpr auto cells = 32UZ;
    constexpr auto cell = 1.0F / float{cells};
    constexpr auto samples = 64UZ;
    constexpr auto moment = 2.25;
    const auto [side, speed, left, margin] = GENERATE(table<simulation_side, float, double, double>(
        {{simulation_side_closed, 1.0F, std::numbers::sqrt2 / 2.0, 0.03}, {simulation_side_closed, 9.0F, std::numbers::sqrt2 / 2.0, 0.05}, {simulation_side_open, 1.0F, 0.0, 0.1}}));
    const auto swell = [](double x) static { return std::cos(std::numbers::pi * x); };
    const auto profile = std::views::indices(samples)
                         | std::views::transform([&](std::size_t column) { return static_cast<float>(swell((static_cast<double>(column) + 0.5) / double{samples})); })
                         | std::ranges::to<std::vector>();
    NS_VALID_UNTIL_END_OF_SCOPE const id<MTLTexture> raised = test::metal::checked(
        gpu.texture(MTLSizeMake(samples, 1U, 1U), MTLPixelFormatR32Float, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, std::as_bytes(std::span{profile}), {.volume = true}));
    const World world{*this, {.frame = frame_step, .history = 1ULL << 26U}};
    const simulation_domain water{.size = {.x = 1.0F, .y = 1.0F, .z = cell}, .lower = {side, side, simulation_side_closed}, .upper = {side, side, simulation_side_closed}};
    const simulation_wave_scene scene{.speed = speed, .absorption = 0.1F, .raised = raised};
    const auto waves = world.create<simulation_waves, simulation_waves_destroy>(simulation_waves_create, &water, cell, &scene);
    const auto heights = world.stored(moment, simulation_waves_field_read, waves, simulation_wave_quantity_slope);
    const auto expected = std::views::indices(cells * cells)
                          | std::views::transform([&](std::size_t at) { return left * swell((static_cast<double>(at % cells) + 0.5) / double{cells}); })
                          | std::ranges::to<std::vector>();
    CHECK_THAT(heights | std::views::elements<0>, RangeEquals(expected, [&](float found, double stated) { return std::abs(double{found} - stated) < margin; }));
}

}
