#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <numeric>
#include <random>

#include "metal/image.hpp"

extern "C" {
#include "graphics/imaging/filters/restoration.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Quieting photon noise keeps the mean light of a flat picture", "[gpu][filters]") {
    constexpr NSUInteger side = 64;
    constexpr Noise_profile noise{.shot = 0.01F, .read = 0.0004F};
    const auto photons = GENERATE(5.0, 30.0);
    CAPTURE(photons);
    std::mt19937 draws{1};
    std::poisson_distribution<int> counted{photons};
    std::normal_distribution<float> electronic{0.0F, std::sqrt(noise.read)};
    with_image(side, side, [&](const Image& image) {
        const auto source = image.plane(side, side, [&](NSUInteger, NSUInteger) {
            const auto light = [&] { return (noise.shot * static_cast<float>(counted(draws))) + electronic(draws); };
            return std::array{light(), light(), light(), 1.0F};
        });
        const auto kept = [&] { return checked(image.gpu.texture(image.extent, MTLPixelFormatRGBA32Float, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite)); };
        const auto [stable, quiet] = std::array{kept(), kept()};
        const auto deviations = image.solid({1.0F, 1.0F, 1.0F, 1.0F}, 2, 1);
        const auto settings = image.uniform(Noise_reduction{.noise = noise, .measured = 0, .luminance = 2, .chroma = 2});
        const test::metal::Dispatch stabilize{
            .entry = "imaging_noise_stabilized",
            .grid = image.extent,
            .buffers = {{.buffer = settings}},
            .textures = {{.texture = stable}, {.index = 1, .texture = source}, {.index = 2, .texture = source}}
        };
        const test::metal::Dispatch filter{
            .entry = "imaging_noise_filtered",
            .grid = image.extent,
            .buffers = {{.buffer = settings}},
            .textures = {{.texture = quiet}, {.index = 1, .texture = stable}, {.index = 2, .texture = deviations}}
        };
        const auto actual = image.pass(
            {.entry = "imaging_noise_restored", .buffers = {{.buffer = settings}}, .textures = {{.index = 1, .texture = quiet}, {.index = 2, .texture = source}, {.index = 3, .texture = source}}},
            {stabilize, filter});
        const auto mean = [](const auto& pixels) {
            return std::ranges::fold_left(pixels, 0.0, [](double sum, const auto& pixel) { return sum + static_cast<double>(pixel[1]); }) / static_cast<double>(std::ranges::size(pixels));
        };
        CHECK_THAT(mean(actual), Catch::Matchers::WithinRel(mean(image.pass("present_copy", {source}, {})), 0.01));
    });
}

}
