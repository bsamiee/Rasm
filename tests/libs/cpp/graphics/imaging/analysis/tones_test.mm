#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <ranges>
#include <vector>

#include "metal/image.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/analysis/tones.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Unequal tiles retain exact extremes or the nearest ranked display levels across a threadgroup stride", "[gpu][analysis]") {
    const auto [low, high] = GENERATE(table<float, float>({{0, 1}, {0.25F, 0.75F}, {0, 0.5F}}));
    CAPTURE(low, high);
    constexpr std::size_t width = 53;
    constexpr std::size_t columns = 3;
    constexpr std::size_t rows = 2;
    constexpr std::size_t height = rows * (tile_tone_threads / (width / columns)) - 1;
    const auto tile = [](std::size_t pixel) static { return ((pixel % width + 1) * columns - 1) / width + columns * (((pixel / width + 1) * rows - 1) / height); };
    const auto level = [&](std::size_t pixel) { return (static_cast<float>(tile(pixel)) * 32.0F + static_cast<float>(pixel % 113) - 8.0F) / 192.0F; };
    const auto covered = [&](std::size_t pixel) { return tile(pixel) != 2 && pixel % 17 != 0; };
    std::array<std::vector<float>, columns * rows> tile_levels;
    std::ranges::for_each(std::views::indices(width * height) | std::views::filter(covered), [&](std::size_t pixel) { tile_levels[tile(pixel)].push_back(std::clamp(level(pixel), 0.0F, 1.0F)); });
    std::ranges::for_each(tile_levels, std::ranges::sort);
    const Tile_tones_parameters settings{.luminance = {.x = 0.5F, .y = 0.25F, .z = 0.25F}, .columns = columns, .rows = rows, .low = low, .high = high};
    with_image(columns, rows, [&](const Image& image) {
        const auto input = image.plane(width, height, [&](NSUInteger x, NSUInteger y) {
            const auto pixel = y * width + x;
            const float alpha = covered(pixel) ? 0.25F : 0.0F;
            return std::array{alpha * level(pixel) * 2, 0.0F, 0.0F, alpha};
        });
        const auto actual = image.pass(
            {.entry = "tile_tones",
                .buffers = {{.index = 0, .buffer = image.uniform(settings)}},
                .textures = {{.index = 1, .texture = input}},
                .threadgroup = MTLSizeMake(tile_tone_threads, 1, 1),
                .threadgroups = image.extent});
        image.each_pixel(actual, [&](NSUInteger column, NSUInteger row, const auto& tones) {
            CAPTURE(column, row);
            const auto& levels = tile_levels[row * columns + column];
            const auto ranked = [&](float share) {
                const auto rank = static_cast<std::size_t>(std::ceil(share * static_cast<float>(levels.size())));
                const auto y = static_cast<double>(levels[std::max(1UZ, rank) - 1]);
                return high - low >= 1 ? y : std::pow(std::round(63 * std::pow(y, 1 / 2.2)) / 63, 2.2);
            };
            const auto expected = levels.empty() ? std::array<double, 4>{} : std::array{ranked(low), ranked(high), 0.0, 1.0};
            CHECK_THAT(tones, Catch::Matchers::RangeEquals(expected, test::Tolerance{2e-6}));
        });
    });
}

}
