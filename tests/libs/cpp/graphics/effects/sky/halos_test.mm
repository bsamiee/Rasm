#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <iterator>
#include <numbers>
#include <ranges>
#include <utility>
#include <vector>

#include "graphics/effects/sky/halos.h"
#include "metal/image.hxx"

namespace effects {

namespace {

using Catch::Matchers::WithinAbs;

// --- [VALUES] --------------------------------------------------------------------------

constexpr double degree = std::numbers::pi / 180;

// --- [TYPES] ---------------------------------------------------------------------------

struct Sample {
    double angle;
    double light;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto brightest(const std::vector<Sample>& seen, double least, double most, double pitch) -> double {
    std::vector<std::pair<double, double>> rings(static_cast<std::size_t>((most - least) / pitch));
    std::ranges::for_each(seen | std::views::filter([&](const Sample& sample) { return sample.angle >= least && sample.angle < most; }), [&](const Sample& sample) {
        auto& [light, count] = rings[static_cast<std::size_t>((sample.angle - least) / pitch)];
        light += sample.light;
        count += 1;
    });
    const auto peak = std::ranges::max_element(rings, {}, [](const std::pair<double, double>& ring) static { return ring.first / ring.second; });
    return least + (pitch * (static_cast<double>(std::ranges::distance(rings.begin(), peak)) + 0.5));
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Rain is brightest 42 degrees from the point opposite the sun, red outside and blue inside, and sends light as far forward as Mie's series", "[gpu][halos]") {
    constexpr NSUInteger angles = 2048;
    const effect_halo_droplets rain{.diameter = 1.0e-3F, .spread = 0.15F, .sizes = 64, .index = {.x = 1.3323F, .y = 1.3344F, .z = 1.3384F}};
    const auto scattered = imaging::with_image(angles, 1, [&](const imaging::Image& image) { return image.pass("effect_droplet_scattering", {}, {image.uniform(rain)}); });
    const auto table = imaging::with_image(angles, 2, [&](const imaging::Image& image) { return image.pass("effect_phase_table", {image.plane(scattered, angles)}, {image.uniform(0.0F)}); });
    const auto bow = [&](std::size_t channel) {
        const auto sample = [&](std::size_t at) { return Sample{.angle = 180.0 - (180.0 * static_cast<double>(at) / (angles - 1)), .light = double{table[at][channel]}}; };
        return brightest(std::views::indices(std::size_t{angles}) | std::views::transform(sample) | std::ranges::to<std::vector>(), 38, 44, 0.25);
    };
    CHECK_THAT(bow(0), WithinAbs(42.0, 0.6));
    CHECK(bow(0) > bow(2));
    CHECK_THAT(double{table[angles][1]}, WithinAbs(0.8834, 0.002));
}

TEST_CASE("Tumbling ice is brightest where its prisms turn light least, 22 degrees from a risen sun", "[gpu][halos]") {
    constexpr NSUInteger side = 512;
    constexpr auto elevation = 0.35F;
    constexpr auto green = 1.3110F;
    imaging::with_image(side, side, [](const imaging::Image& image) static {
        const effect_halo_crystals ice{
            .populations = {{.share = 1, .aspect = 1.5F, .axis = 0, .tilt = std::numbers::pi_v<float>, .roll = std::numbers::pi_v<float>}},
            .count = 1,
            .elevation = elevation,
            .source = 0,
            .index = {.x = 1.3090F, .y = green, .z = 1.3150F},
            .seed = 5
        };
        const auto bins = imaging::checked(image.gpu.upload(std::vector<std::uint32_t>(3 * side * side + 3)));
        const std::array<std::uint32_t, 2> extent{side, side};
        const auto crystals = image.uniform(ice);
        const auto light = image.pass({.entry = "effect_crystal_scattering", .buffers = {{.index = 0, .buffer = bins}, {.index = 1, .buffer = crystals}}},
            {test::metal::Dispatch{
                .entry = "effect_crystal_rays",
                .grid = MTLSizeMake(2048, 1024, 1),
                .buffers = {{.index = 0, .buffer = bins}, {.index = 1, .buffer = crystals}, {.index = 2, .buffer = image.uniform(extent)}}
            }});
        const auto sample = [&](std::size_t at) {
            const auto row = at / side;
            const double azimuth = std::numbers::pi * (static_cast<double>(at % side) + 0.5) / side;
            const double rise = (2 * (static_cast<double>(row) + 0.5) / side) - 1;
            const double toward = (rise * std::sin(double{elevation})) + (std::sqrt(1 - (rise * rise)) * std::cos(azimuth) * std::cos(double{elevation}));
            return Sample{.angle = std::acos(std::clamp(toward, -1.0, 1.0)) / degree, .light = double{light[at][1]}};
        };
        const auto least_turn = (2 * std::asin(double{green} * std::sin(30 * degree)) / degree) - 60;
        CHECK_THAT(brightest(std::views::indices(light.size()) | std::views::transform(sample) | std::ranges::to<std::vector>(), 10, 40, 1), WithinAbs(least_turn, 1.0));
    });
}

}
