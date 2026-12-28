#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <numbers>
#include <ranges>
#include <utility>
#include <vector>

#include "metal/image.hpp"

extern "C" {
#include "graphics/effects/sky/halos.h"
}

namespace effects {

using Catch::Matchers::WithinAbs;

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr double degree = std::numbers::pi / 180;

auto brightest(const std::vector<double>& light, double least, double pitch) -> double {
    return least + pitch * (static_cast<double>(std::ranges::distance(light.begin(), std::ranges::max_element(light))) + 0.5);
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Rain bends its brightest light 42 degrees from the point opposite the sun, red outside and blue inside", "[gpu][halos]") {
    constexpr NSUInteger angles = 2048;
    imaging::with_image(angles, 1, [](const imaging::Image& image) static {
        const effect_halo_droplets rain{.diameter = 1.0e-3F, .spread = 0.15F, .sizes = 64, .index = {1.3323F, 1.3344F, 1.3384F}};
        const auto light = image.pass("effect_droplet_scattering", {}, {image.uniform(rain)});
        const auto bow = [&](std::size_t channel) {
            constexpr double least = 38;
            constexpr double pitch = 0.25;
            std::vector<double> summed(24);
            std::ranges::for_each(std::views::indices(light.size()), [&](std::size_t at) {
                const double opposite = 180.0 - 180.0 * static_cast<double>(at) / (angles - 1);
                const auto bin = static_cast<std::ptrdiff_t>(std::floor((opposite - least) / pitch));
                std::ranges::for_each(summed | std::views::drop(std::max(bin, std::ptrdiff_t{0})) | std::views::take(bin >= 0 ? 1 : 0), [&](double& held) { held += double{light[at][channel]}; });
            });
            return brightest(summed, least, pitch);
        };
        CHECK_THAT(bow(0), WithinAbs(42.0, 0.6));
        CHECK(bow(0) > bow(2));
    });
}

TEST_CASE("A phase table holds even light as even, half of it within a right angle", "[gpu][halos]") {
    constexpr NSUInteger angles = 1025;
    constexpr float even = 0.25F * std::numbers::inv_pi_v<float>;
    imaging::with_image(angles, 2, [](const imaging::Image& image) static {
        const auto table = image.pass("effect_phase_table", {image.solid({even, even, even, 0}, angles)}, {image.uniform(0.0F)});
        std::ranges::for_each(std::views::iota(NSUInteger{1}, angles), [&](NSUInteger at) {
            CAPTURE(at);
            CHECK_THAT(table[at][0], WithinAbs(even, 1e-4));
            CHECK_THAT(double{table[at][3]}, WithinAbs(0.5 - 0.5 * std::cos(std::numbers::pi * static_cast<double>(at) / (angles - 1)), 2e-3));
        });
        CHECK_THAT(table[angles][0], WithinAbs(0, 1e-3));
    });
}

TEST_CASE("Tumbling ice is brightest 22 degrees from the sun, whatever its height", "[gpu][halos]") {
    constexpr NSUInteger side = 512;
    const auto elevation = GENERATE(0.0F, 0.35F);
    CAPTURE(elevation);
    imaging::with_image(side, side, [elevation](const imaging::Image& image) {
        const effect_halo_crystals ice{
            .populations = {{.share = 1, .aspect = 1.5F, .axis = 0, .tilt = std::numbers::pi_v<float>, .roll = std::numbers::pi_v<float>}},
            .count = 1,
            .elevation = elevation,
            .source = 0,
            .index = {1.3090F, 1.3110F, 1.3150F},
            .seed = 5
        };
        const auto bins = imaging::checked(image.gpu.upload(std::vector<std::uint32_t>(3 * side * side + 3)));
        const std::array<std::uint32_t, 2> extent{side, side};
        const auto light = image.pass({.entry = "effect_crystal_scattering", .buffers = {{.index = 0, .buffer = bins}, {.index = 1, .buffer = image.uniform(ice)}}},
            {test::metal::Dispatch{
                .entry = "effect_crystal_rays",
                .grid = MTLSizeMake(2048, 1024, 1),
                .buffers = {{.index = 0, .buffer = bins}, {.index = 1, .buffer = image.uniform(ice)}, {.index = 2, .buffer = image.uniform(extent)}}
            }});
        constexpr double least = 10;
        constexpr double pitch = 1;
        std::vector<std::pair<double, double>> rings(30);
        image.each_pixel(light, [&](NSUInteger x, NSUInteger y, const std::array<float, 4>& texel) {
            const double azimuth = std::numbers::pi * (static_cast<double>(x) + 0.5) / side;
            const double rise = 2 * (static_cast<double>(y) + 0.5) / side - 1;
            const double toward = rise * std::sin(double{elevation}) + std::sqrt(1 - rise * rise) * std::cos(azimuth) * std::cos(double{elevation});
            const auto ring = static_cast<std::ptrdiff_t>(std::floor((std::acos(std::clamp(toward, -1.0, 1.0)) / degree - least) / pitch));
            std::ranges::for_each(
                rings | std::views::drop(std::max(ring, std::ptrdiff_t{0})) | std::views::take(ring >= 0 ? 1 : 0), [&](auto& held) { held = {held.first + double{texel[1]}, held.second + 1}; });
        });
        const auto means = rings | std::views::transform([](const auto& held) static { return held.first / held.second; }) | std::ranges::to<std::vector>();
        CHECK_THAT(brightest(means, least, pitch), WithinAbs(22.5, 1.01));
    });
}

}
