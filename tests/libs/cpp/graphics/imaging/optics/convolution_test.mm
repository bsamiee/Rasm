#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <optional>
#include <ranges>
#include <string>
#include <vector>

#include "../image.hpp"
#include "catch2/tolerance.hpp"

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
    const Image image{.extent = MTLSizeMake(width, height, 1)};
    const auto ramp = [](int x, int y) static { return static_cast<float>(std::clamp(x, 0, width - 1) + (10 * std::clamp(y, 0, height - 1))); };
    const auto input = std::views::indices(width * height) | std::views::transform([&](int pixel) {
        const float value = ramp(pixel % width, pixel / width);
        return std::array{value, 2 * value, -value, 1.0F};
    }) | std::ranges::to<std::vector>();
    constexpr Convolution window{.width = 3U, .height = 2U, .origin_x = -1, .origin_y = 0, .across = metal_wrap_mode_code_clamp, .down = metal_wrap_mode_code_clamp};
    constexpr std::array weights{1.0F / 8, 2.0F / 8, 3.0F / 8, -1.0F / 8, 5.0F / 8, -2.0F / 8};
    const auto actual = test::metal::rgba32f_pass(image.gpu,
        {.entry = entry,
            .grid = image.extent,
            .buffers =
                {{.index = 0, .buffer = checked(image.gpu.upload(std::array{window}))},
                    {.index = 1, .buffer = checked(image.gpu.upload(std::array{metal_grid_origin{}}))},
                    {.index = 2, .buffer = checked(image.gpu.upload(weights))}},
            .textures = {{.index = 1, .texture = image.plane(input, width)}},
            .threadgroup = MTLSizeMake(4, 2, 1)});
    std::ranges::for_each(std::views::indices(width * height), [&](int pixel) {
        const int x = pixel % width;
        const int y = pixel / width;
        CAPTURE(x, y);
        const auto taps = std::views::indices(weights.size()) | std::views::transform([&](std::size_t tap) {
            const auto column = static_cast<int>(tap % window.width);
            const auto row = static_cast<int>(tap / window.width);
            return weights[tap] * ramp(x + window.origin_x + column, y + window.origin_y + row);
        });
        const float sum = std::ranges::fold_left(taps, 0.0F, std::plus{});
        CHECK_THAT(actual[static_cast<std::size_t>(pixel)], Catch::Matchers::RangeEquals(std::array{sum, 2 * sum, -sum, 1.0F}, test::Tolerance{1e-5}));
    });
}

TEST_CASE("Convolution sums every tap of a window deeper than the widest blur a host requests", "[gpu][optics]") {
    const auto [across, down] = GENERATE(table<std::uint32_t, std::uint32_t>({{16384U, 1U}, {1U, 16384U}, {128U, 128U}}));
    CAPTURE(across, down);
    const Image image{.extent = MTLSizeMake(2, 2, 1)};
    const Convolution window{
        .width = across,
        .height = down,
        .origin_x = -static_cast<std::int32_t>(across / 2U),
        .origin_y = -static_cast<std::int32_t>(down / 2U),
        .across = metal_wrap_mode_code_clamp,
        .down = metal_wrap_mode_code_clamp
    };
    const auto actual = test::metal::rgba32f_pass(image.gpu,
        {.entry = "convolution",
            .grid = image.extent,
            .buffers =
                {{.index = 0, .buffer = checked(image.gpu.upload(std::array{window}))},
                    {.index = 1, .buffer = checked(image.gpu.upload(std::array{metal_grid_origin{}}))},
                    {.index = 2, .buffer = checked(image.gpu.upload(std::vector(static_cast<std::size_t>(across) * down, 1.0F / 16384)))}},
            .textures = {{.index = 1, .texture = image.plane(std::vector(4, std::array{1.0F, 1.0F, 1.0F, 1.0F}), 2)}}});
    std::ranges::for_each(actual, [](const std::array<float, 4>& texel) { CHECK(texel == std::array{1.0F, 1.0F, 1.0F, 1.0F}); });
}

}
