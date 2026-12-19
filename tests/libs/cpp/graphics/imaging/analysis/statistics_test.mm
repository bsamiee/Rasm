#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <ranges>
#include <vector>

#include "../image.hpp"
#include "catch2/tolerance.hpp"

extern "C" {
#include "graphics/imaging/analysis/statistics.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Reach counts only paired samples and reports both maximum and total channel error", "[gpu][analysis]") {
    const auto stored = GENERATE(0U, 1U);
    const auto error = GENERATE(0.0F, 0.03125F, 0.125F);
    CAPTURE(stored, error);
    const Reach_samples settings{.region = {.left = 1, .top = 1, .right = 6, .bottom = 2}, .stored = stored};
    with_image(7, 3, [&](const Image& image) {
        const auto samples = [&](float shift, float alpha, NSUInteger hole) {
            const float scale = stored != 0U ? alpha : 1.0F;
            return image.plane(image.extent.width, image.extent.height, [=](NSUInteger x, NSUInteger y) {
                return std::array{scale * (0.25F + shift), scale * (0.75F - 3 * shift), scale * (0.5F + 2 * shift), y == 1 && x == hole ? 0.0F : alpha};
            });
        };
        const auto actual = image.pass("reach_samples", {samples(error, 0.5F, 2), samples(0, 0.25F, 4)}, {image.uniform(settings)});
        image.each_pixel(actual, [&](NSUInteger x, NSUInteger y, const auto& reach) {
            CAPTURE(x, y);
            CHECK(reach == (y == 1 && x % 2 == 1 ? std::array{3 * error, 6 * error, 0.0F, 1.0F} : std::array<float, 4>{}));
        });
    });
}

TEST_CASE("Chroma measures channel spread in straight light and excludes uncovered or nonfinite samples", "[gpu][analysis]") {
    const auto bias = GENERATE(-0.5F, 0.375F, 2.0F);
    CAPTURE(bias);
    const std::array input{
        std::array{1.0F, 0.0F, 0.0F, 1.0F},
        std::array{bias, bias + 0.75F, bias + 0.25F, 0.25F},
        std::array{bias, bias, bias, 1.0F},
        std::array{2.0F, 0.0F, 0.0F, 0.0F},
        std::array{0.0F, std::numeric_limits<float>::infinity(), 0.0F, 1.0F}
    };
    constexpr std::array<std::array<float, 4>, 5> expected{{{}, {0.75F, 0.0F, 0.0F, 1.0F}, {0.0F, 0.0F, 0.0F, 1.0F}, {}, {}}};
    constexpr Chromatic_chroma_samples settings{.region = {.left = 1, .top = 0, .right = 5, .bottom = 1}};
    with_image(input.size(), 1, [&](const Image& image) {
        CHECK_THAT(image.pass("chromatic_chroma", {image.plane(input, input.size())}, {image.uniform(settings)}), Catch::Matchers::RangeEquals(expected));
    });
}

TEST_CASE("Chromatic bands accumulate straight RGB and its weight in the same units", "[gpu][analysis]") {
    const auto [kind, first, second, third, weight, neutral] = GENERATE(table<Chromatic_weight_code, float, float, float, float, float>(
        {{chromatic_weight_code_uniform, 0, 0, 0, 1, 1},
            {chromatic_weight_code_powered, 2, 1, 0.125F, 0.25F, 0.125F},
            {chromatic_weight_code_powered, 1, 0, 0, 0.5F, 0.125F},
            {chromatic_weight_code_linear_luma, -0.5F, 2, 0, 0.5F, 0}}));
    const auto alpha = GENERATE(0.25F, 1.0F);
    CAPTURE(kind, first, second, third, alpha);
    const std::array color{0.75F, 0.5F, 0.25F, alpha};
    const std::array input{color, std::array{0.125F, 0.125F, 0.125F, alpha}, std::array{1.0F, 1.0F, 1.0F, 0.0F}, color};
    const std::array weights{weight, neutral, 0.0F, 0.0F};
    const Chromatic_band_parameters settings{
        .luminance = {.x = 0.25F, .y = 0.5F, .z = 0.25F}, .region = {.left = 0, .top = 0, .right = 3, .bottom = 1}, .kind = kind, .a = first, .b = second, .c = third
    };
    with_image(input.size(), 1, [&](const Image& image) {
        const auto actual = image.pass("chromatic_band", {image.plane(input, input.size())}, {image.uniform(settings)});
        image.each_pixel(actual, [&](NSUInteger x, NSUInteger, const auto& band) {
            CAPTURE(x);
            const auto w = weights[x];
            CHECK_THAT(band, Catch::Matchers::RangeEquals(std::array{input[x][0] * w, input[x][1] * w, input[x][2] * w, w}, test::Tolerance{2e-6}));
        });
    });
}

TEST_CASE("Histogram accumulation and readback preserve odd integer counts above float precision", "[gpu][analysis]") {
    constexpr std::uint32_t boundary = 1U << static_cast<unsigned>(std::numeric_limits<float>::digits);
    constexpr std::array source{std::array{1.0F, 2.0F, 4.0F, 0.5F}, std::array{4.0F, 1.0F, 2.0F, 0.75F}, std::array{1.0F, 4.0F, 1.0F, 0.0F}, std::array{2.0F, 1.0F, 2.0F, 1.0F}};
    constexpr std::array initial{boundary, 2U, 6U, 11U, boundary, 17U, 23U, 25U, boundary, 31U, boundary + 1U, 37U};
    constexpr std::array expected{std::array{boundary + 1U, 13U, 23U, 32U}, std::array{3U, boundary + 1U, 27U, boundary + 3U}, std::array{7U, 17U, boundary + 1U, 37U}};
    constexpr Histogram_accumulate settings{
        .luminance = {.x = 0.5F, .y = 0.25F, .z = 0.25F}, .bins_per_stop = 1, .bins = expected.size(), .floor = 0.5F, .reference = 1, .origin = 0, .linear_span = 0, .alpha = metal_pixel_alpha_straight
    };
    with_image(expected.size(), 1, [&](const Image& image) {
        const auto output = checked(image.gpu.texture(image.extent, MTLPixelFormatRGBA32Uint, MTLTextureUsageShaderWrite));
        const auto counters = checked(image.gpu.upload(initial));
        const auto origin = image.uniform(metal_grid_origin{});
        const std::array steps{
            Step{test::metal::Dispatch{
                .entry = "histogram_accumulate",
                .grid = MTLSizeMake(source.size(), 1, 1),
                .buffers = {{.index = 0, .buffer = image.uniform(settings)}, {.index = 1, .buffer = origin}, {.index = 2, .buffer = counters}},
                .textures = {{.index = 0, .texture = image.plane(source, source.size())}}
            }},
            Step{test::metal::Dispatch{
                .entry = "histogram_integer_counts", .grid = image.extent, .buffers = {{.index = 1, .buffer = origin}, {.index = 2, .buffer = counters}}, .textures = {{.index = 0, .texture = output}}
            }}
        };
        const auto actual = checked(image.gpu.run(steps).and_then([&](const test::metal::Commit_timing&) { return image.gpu.read_texture<std::array<std::uint32_t, 4>>(output); }));
        CHECK_THAT(actual, Catch::Matchers::RangeEquals(expected));
    });
}

TEST_CASE("Unequal tiles retain exact extremes or the nearest ranked display levels across a threadgroup stride", "[gpu][analysis]") {
    const auto [low, high] = GENERATE(table<float, float>({{0, 1}, {0.25F, 0.75F}, {0, 0.5F}}));
    CAPTURE(low, high);
    constexpr std::size_t width = 53;
    constexpr std::size_t height = 35;
    constexpr std::size_t columns = 3;
    constexpr std::size_t rows = 2;
    const auto tile = [](std::size_t pixel) static { return ((pixel % width + 1) * columns - 1) / width + columns * (((pixel / width + 1) * rows - 1) / height); };
    const auto level = [&](std::size_t pixel) { return (static_cast<float>(tile(pixel)) * 32.0F + static_cast<float>(pixel % 113) - 8.0F) / 192.0F; };
    const auto covered = [&](std::size_t pixel) { return tile(pixel) != 2 && pixel % 17 != 0; };
    const Tile_tones_parameters settings{.luminance = {.x = 0.5F, .y = 0.25F, .z = 0.25F}, .columns = columns, .rows = rows, .low = low, .high = high};
    with_image(columns, rows, [&](const Image& image) {
        const auto input = image.plane(width, height, [&](NSUInteger x, NSUInteger y) {
            const auto pixel = y * width + x;
            const float alpha = covered(pixel) ? 0.25F : 0.0F;
            return std::array{alpha * level(pixel) * 2, 0.0F, 0.0F, alpha};
        });
        const auto actual = test::metal::rgba32f_pass(image.gpu,
            {.entry = "tile_tones",
                .grid = image.extent,
                .buffers = {{.index = 0, .buffer = image.uniform(settings)}},
                .textures = {{.index = 1, .texture = input}},
                .threadgroup = MTLSizeMake(16, 16, 1),
                .threadgroups = image.extent});
        image.each_pixel(actual, [&](NSUInteger column, NSUInteger row, const auto& tones) {
            CAPTURE(column, row);
            auto levels = std::views::indices(width * height)
                          | std::views::filter([&](std::size_t pixel) { return tile(pixel) == row * columns + column && covered(pixel); })
                          | std::views::transform([&](std::size_t pixel) { return std::clamp(level(pixel), 0.0F, 1.0F); })
                          | std::ranges::to<std::vector>();
            std::ranges::sort(levels);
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
