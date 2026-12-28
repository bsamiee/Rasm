#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cstdint>
#include <limits>
#include <ranges>

#include "metal/image.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/filters/edges.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Line width sets the ink fraction independently of the background opacity floor", "[gpu][optics]") {
    const float floor = GENERATE(0.0F, 0.375F, 1.0F);
    CAPTURE(floor);
    constexpr NSUInteger width = 8;
    constexpr auto label_scale = static_cast<float>(std::numeric_limits<std::uint16_t>::max());
    with_image(width, 1, [&](const Image& image) {
        const auto mask = image.plane(width, 1, [](NSUInteger x, NSUInteger) static { return std::array{static_cast<float>(x) / width, 0.0F, 0.0F, 1.0F}; });
        const auto labels = image.plane(width, 1, [](NSUInteger x, NSUInteger) static { return std::array{static_cast<float>(x + 1U) / label_scale, 2.0F / label_scale, 0.0F, 0.0F}; });
        const Lines_parameters settings{.width = {.coverage = std::bit_cast<metal_table_texture>(mask.gpuResourceID), .value = 4, .least = 0}, .floor = floor, .width_by_strength = 0};
        const auto actual =
            image.pass("imaging_lines", {labels, image.solid({}, width), image.solid({1.0F, 0.0F, 0.0F, 1.0F}), image.solid({0.0F, 0.0F, 1.0F, 1.0F})}, {image.uniform(settings)}, {mask});
        image.each_pixel(actual, [&](NSUInteger x, NSUInteger, const auto& texel) {
            CAPTURE(x);
            const float line = settings.width.value * static_cast<float>(x) / width;
            const float ink = std::clamp(0.5F * (line - 1.0F), 0.0F, 1.0F);
            const float paper = settings.floor * (1.0F - ink);
            CHECK(texel == std::array{ink, 0.0F, paper, ink + paper});
        });
    });
}

TEST_CASE("A bank of filters answers with its strongest filter or the root of the sum of their squares", "[gpu][optics]") {
    const auto [strongest, expected] = GENERATE(table<std::uint32_t, float>({{0U, 10.0F}, {1U, 8.0F}}));
    CAPTURE(strongest);
    constexpr NSUInteger side = 7;
    constexpr NSUInteger middle = side / 2;
    constexpr auto taps = 9UZ;
    with_image(side, side, [&](const Image& image) {
        const auto dot = image.plane(side, side, [](NSUInteger x, NSUInteger y) static {
            const float light = x == middle && y == middle ? 1.0F : 0.0F;
            return std::array{light, light, light, 1.0F};
        });
        const imaging_edge_filters filters{
            .window = {.width = 3U, .height = 3U, .origin_x = -1, .origin_y = -1, .across = metal_wrap_mode_code_clamp, .down = metal_wrap_mode_code_clamp},
            .count = 2U,
            .strongest = strongest,
            .gain = 2.0F
        };
        std::array<float, 2 * taps> weights{};
        std::ranges::fill(weights | std::views::take(taps), 3.0F);
        std::ranges::fill(weights | std::views::drop(taps), -4.0F);
        const auto actual = image.pass(
            {.entry = "imaging_edge_response",
                .buffers = {{.index = 0, .buffer = image.uniform(filters)}, {.index = 2, .buffer = checked(image.gpu.upload(weights))}},
                .textures = {{.index = 1, .texture = dot}},
                .threadgroup = MTLSizeMake(4, 2, 1)});
        image.each_pixel(actual, [&](NSUInteger x, NSUInteger y, const auto& texel) {
            CAPTURE(x, y);
            const bool near = x + 1 >= middle && x <= middle + 1 && y + 1 >= middle && y <= middle + 1;
            const float answer = near ? expected : 0.0F;
            CHECK_THAT(texel, Catch::Matchers::RangeEquals(std::array{answer, answer, answer, 1.0F}, test::Tolerance{1e-5}));
        });
    });
}

}
