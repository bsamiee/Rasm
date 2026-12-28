#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <ranges>

#include "metal/image.hpp"

extern "C" {
#include "graphics/imaging/filters/morphology.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("An extremum along any axis equals a search of every pixel in reach", "[gpu][filters]") {
    constexpr NSInteger width = 13;
    constexpr NSInteger height = 9;
    const auto [across, down] = GENERATE(std::pair{1, 0}, std::pair{0, 1}, std::pair{1, 1}, std::pair{-1, 1});
    const auto radius = GENERATE(-20, -3, 1, 4, 20);
    const auto level = [](NSInteger x, NSInteger y) static { return static_cast<float>(((x * 37) + (y * 101)) % 64); };
    with_image(width, height, [&](const Image& image) {
        const auto source = image.plane(width, height, [&](NSUInteger x, NSUInteger y) { return std::array{level(static_cast<NSInteger>(x), static_cast<NSInteger>(y)), 0.0F, 0.0F, 1.0F}; });
        const auto runs = checked(image.gpu.texture(image.extent, MTLPixelFormatRGBA32Float, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, {}, {.slices = 2}));
        const auto settings = image.uniform(Extremum{.radius = static_cast<float>(radius), .across = across, .down = down});
        const test::metal::Dispatch sweep{
            .entry = "imaging_extremum_runs",
            .grid = MTLSizeMake(down == 0 ? 1 : width, down == 0 ? height : 1, 2),
            .buffers = {{.buffer = settings}},
            .textures = {{.texture = runs}, {.index = 1, .texture = source}}
        };
        const auto actual = image.pass({.entry = "imaging_extremum", .buffers = {{.buffer = settings}}, .textures = {{.index = 1, .texture = source}, {.index = 2, .texture = runs}}}, {sweep});
        image.each_pixel(actual, [&](NSUInteger x, NSUInteger y, const auto& pixel) {
            CAPTURE(x, y, across, down, radius);
            const auto reached = std::views::iota(-std::abs(radius), std::abs(radius) + 1)
                                 | std::views::transform([&](NSInteger step) { return std::pair{static_cast<NSInteger>(x) + (step * across), static_cast<NSInteger>(y) + (step * down)}; })
                                 | std::views::filter([](auto at) static { return at.first >= 0 && at.first < width && at.second >= 0 && at.second < height; })
                                 | std::views::transform([&](auto at) { return level(at.first, at.second); })
                                 | std::ranges::to<std::vector>();
            CHECK_THAT(pixel[0], Catch::Matchers::WithinULP(radius > 0 ? std::ranges::max(reached) : std::ranges::min(reached), 0));
        });
    });
}

}
