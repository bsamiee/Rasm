#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <ranges>
#include <string>
#include <vector>

#include "catch2/tolerance.hpp"
#include "metal/image.hpp"

extern "C" {
#include "graphics/imaging/optics/convolution.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Convolution weighs each clamped neighbour by the tap at its offset", "[gpu][optics]") {
    const auto entry = GENERATE(std::string{"convolution"}, std::string{"convolution_tiled"});
    CAPTURE(entry);
    constexpr int width = 5;
    constexpr int height = 3;
    constexpr Convolution window{.width = 3U, .height = 2U, .origin_x = -1, .origin_y = 0, .across = metal_wrap_mode_code_clamp, .down = metal_wrap_mode_code_clamp};
    constexpr std::array weights{1.0F / 8, 2.0F / 8, 3.0F / 8, -1.0F / 8, 5.0F / 8, -2.0F / 8};
    with_image(width, height, [&](const Image& image) {
        const auto ramp = [](int x, int y) static { return static_cast<float>(x + (2 * width * y)); };
        const auto input = image.plane(width, height, [&](std::size_t x, std::size_t y) {
            const float value = ramp(static_cast<int>(x), static_cast<int>(y));
            return std::array{value, 2 * value, -value, 1.0F};
        });
        const auto actual = image.pass(
            {.entry = entry,
                .buffers = {{.index = 0, .buffer = image.uniform(window)}, {.index = 2, .buffer = checked(image.gpu.upload(weights))}},
                .textures = {{.index = 1, .texture = input}},
                .threadgroup = MTLSizeMake(4, 2, 1)});
        image.each_pixel(actual, [&](std::size_t x, std::size_t y, const auto& texel) {
            CAPTURE(x, y);
            const float sum = std::ranges::fold_left(std::views::enumerate(weights), 0.0F, [&](float total, const auto& tap) {
                const auto [index, weight] = tap;
                const int u = std::clamp(static_cast<int>(x) + window.origin_x + static_cast<int>(index % window.width), 0, width - 1);
                const int v = std::clamp(static_cast<int>(y) + window.origin_y + static_cast<int>(index / window.width), 0, height - 1);
                return total + weight * ramp(u, v);
            });
            CHECK_THAT(texel, Catch::Matchers::RangeEquals(std::array{sum, 2 * sum, -sum, 1.0F}, test::Tolerance{1e-5}));
        });
    });
}

TEST_CASE("Convolution sums every tap of a window deeper than the widest blur a host requests", "[gpu][optics]") {
    constexpr auto taps = static_cast<std::uint32_t>(Image::table_width);
    constexpr auto square = 1U << ((std::bit_width(taps) - 1U) / 2U);
    const auto [across, down] = GENERATE_COPY(table<std::uint32_t, std::uint32_t>({{taps, 1U}, {1U, taps}, {square, square}}));
    CAPTURE(across, down);
    constexpr auto side = 2UZ;
    with_image(side, side, [&](const Image& image) {
        const Convolution window{
            .width = across,
            .height = down,
            .origin_x = -static_cast<std::int32_t>(across / 2U),
            .origin_y = -static_cast<std::int32_t>(down / 2U),
            .across = metal_wrap_mode_code_clamp,
            .down = metal_wrap_mode_code_clamp
        };
        const auto count = static_cast<std::size_t>(across) * down;
        const std::vector weights(count, 1.0F / static_cast<float>(count));
        constexpr std::array white{1.0F, 1.0F, 1.0F, 1.0F};
        const auto actual = image.pass(
            {.entry = "convolution",
                .buffers = {{.index = 0, .buffer = image.uniform(window)}, {.index = 2, .buffer = checked(image.gpu.upload(weights))}},
                .textures = {{.index = 1, .texture = image.solid(white, side, side)}}});
        CHECK_THAT(actual, Catch::Matchers::RangeEquals(std::views::repeat(white, side * side)));
    });
}

}
