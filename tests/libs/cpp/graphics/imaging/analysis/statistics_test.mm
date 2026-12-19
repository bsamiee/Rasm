#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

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
    const Image image{.extent = MTLSizeMake(7, 3, 1)};
    const Reach_samples settings{.region = {.left = 1, .top = 1, .right = 6, .bottom = 2}, .stored = stored};
    const auto samples = [&](float shift, float alpha, std::size_t hole) {
        const float scale = stored != 0U ? alpha : 1.0F;
        return std::views::indices(21UZ)
               | std::views::transform([=](std::size_t pixel) { return std::array{scale * (0.25F + shift), scale * (0.75F - 3 * shift), scale * (0.5F + 2 * shift), pixel == hole ? 0.0F : alpha}; })
               | std::ranges::to<std::vector>();
    };
    const auto source = samples(error, 0.5F, 9);
    const auto reference = samples(0, 0.25F, 11);
    const auto actual = test::metal::rgba32f_pass(image.gpu,
        {.entry = "reach_samples",
            .grid = image.extent,
            .buffers = {{.index = 0, .buffer = checked(image.gpu.upload(std::array{settings}))}},
            .textures = {{.index = 1, .texture = image.plane(source, 7)}, {.index = 2, .texture = image.plane(reference, 7)}}});
    const auto expected = std::views::indices(source.size())
                          | std::views::transform([=](std::size_t pixel) { return pixel == 8 || pixel == 10 || pixel == 12 ? std::array{3 * error, 6 * error, 0.0F, 1.0F} : std::array<float, 4>{}; })
                          | std::ranges::to<std::vector>();
    CHECK_THAT(actual, Catch::Matchers::RangeEquals(expected));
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
    const Image image{.extent = MTLSizeMake(input.size(), 1, 1)};
    const Chromatic_chroma_samples settings{.region = {.left = 1, .top = 0, .right = 5, .bottom = 1}};
    const auto actual = test::metal::rgba32f_pass(image.gpu,
        {.entry = "chromatic_chroma",
            .grid = image.extent,
            .buffers = {{.index = 0, .buffer = checked(image.gpu.upload(std::array{settings}))}},
            .textures = {{.index = 1, .texture = image.plane(input, input.size())}}});
    constexpr std::array<float, 4> excluded{};
    constexpr std::array expected{excluded, std::array{0.75F, 0.0F, 0.0F, 1.0F}, std::array{0.0F, 0.0F, 0.0F, 1.0F}, excluded, excluded};
    CHECK_THAT(actual, Catch::Matchers::RangeEquals(expected));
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
    const Image image{.extent = MTLSizeMake(input.size(), 1, 1)};
    const Chromatic_band_parameters settings{
        .luminance = {.x = 0.25F, .y = 0.5F, .z = 0.25F}, .region = {.left = 0, .top = 0, .right = 3, .bottom = 1}, .kind = kind, .a = first, .b = second, .c = third
    };
    const auto actual = test::metal::rgba32f_pass(image.gpu,
        {.entry = "chromatic_band",
            .grid = image.extent,
            .buffers = {{.index = 0, .buffer = checked(image.gpu.upload(std::array{settings}))}},
            .textures = {{.index = 1, .texture = image.plane(input, input.size())}}});
    const std::array weights{weight, neutral, 0.0F, 0.0F};
    std::ranges::for_each(std::views::indices(input.size()), [&](std::size_t pixel) {
        CAPTURE(pixel);
        const auto w = weights[pixel];
        const std::array expected{input[pixel][0] * w, input[pixel][1] * w, input[pixel][2] * w, w};
        CHECK_THAT(actual[pixel], Catch::Matchers::RangeEquals(expected, test::Tolerance{2e-6}));
    });
}

TEST_CASE("Histogram accumulation and readback preserve odd integer counts above float precision", "[gpu][analysis]") {
    constexpr std::uint32_t boundary = 1U << static_cast<unsigned>(std::numeric_limits<float>::digits);
    constexpr std::array source{std::array{1.0F, 2.0F, 4.0F, 0.5F}, std::array{4.0F, 1.0F, 2.0F, 0.75F}, std::array{1.0F, 4.0F, 1.0F, 0.0F}, std::array{2.0F, 1.0F, 2.0F, 1.0F}};
    constexpr std::array initial{boundary, 2U, 6U, 11U, boundary, 17U, 23U, 25U, boundary, 31U, boundary + 1U, 37U};
    constexpr std::array expected{std::array{boundary + 1U, 13U, 23U, 32U}, std::array{3U, boundary + 1U, 27U, boundary + 3U}, std::array{7U, 17U, boundary + 1U, 37U}};
    const Image image{.extent = MTLSizeMake(expected.size(), 1, 1)};
    const Histogram_accumulate settings{
        .luminance = {.x = 0.5F, .y = 0.25F, .z = 0.25F}, .bins_per_stop = 1, .bins = expected.size(), .floor = 0.5F, .reference = 1, .origin = 0, .linear_span = 0, .alpha = metal_pixel_alpha_straight
    };
    const auto output = checked(image.gpu.texture(image.extent, MTLPixelFormatRGBA32Uint, MTLTextureUsageShaderWrite));
    const auto counters = checked(image.gpu.upload(initial));
    const auto origin = checked(image.gpu.upload(std::array{metal_grid_origin{}}));
    const std::array steps{
        Step{test::metal::Dispatch{
            .entry = "histogram_accumulate",
            .grid = MTLSizeMake(source.size(), 1, 1),
            .buffers = {{.index = 0, .buffer = checked(image.gpu.upload(std::array{settings}))}, {.index = 1, .buffer = origin}, {.index = 2, .buffer = counters}},
            .textures = {{.index = 0, .texture = image.plane(source, source.size())}}
        }},
        Step{test::metal::Dispatch{
            .entry = "histogram_integer_counts", .grid = image.extent, .buffers = {{.index = 1, .buffer = origin}, {.index = 2, .buffer = counters}}, .textures = {{.index = 0, .texture = output}}
        }}
    };
    const auto actual = checked(image.gpu.run(steps).and_then([&](const test::metal::Commit_timing&) { return image.gpu.read_texture<std::array<std::uint32_t, 4>>(output); }));
    CHECK_THAT(actual, Catch::Matchers::RangeEquals(expected));
}

TEST_CASE("Unequal tiles retain exact extremes or the nearest ranked display levels across a threadgroup stride", "[gpu][analysis]") {
    const auto [low, high] = GENERATE(table<float, float>({{0, 1}, {0.25F, 0.75F}, {0, 0.5F}}));
    constexpr std::size_t width = 53;
    constexpr std::size_t height = 35;
    constexpr std::size_t columns = 3;
    constexpr std::size_t rows = 2;
    const auto tile = [](std::size_t pixel) static { return ((pixel % width + 1) * columns - 1) / width + columns * (((pixel / width + 1) * rows - 1) / height); };
    const auto level = [&](std::size_t pixel) { return (static_cast<float>(tile(pixel)) * 32.0F + static_cast<float>(pixel % 113) - 8.0F) / 192.0F; };
    const auto input = std::views::indices(width * height) | std::views::transform([&](std::size_t pixel) {
        const float alpha = tile(pixel) == 2 || pixel % 17 == 0 ? 0.0F : 0.25F;
        return std::array{alpha * level(pixel) * 2, 0.0F, 0.0F, alpha};
    }) | std::ranges::to<std::vector>();
    const Image image{.extent = MTLSizeMake(columns, rows, 1)};
    const Tile_tones_parameters settings{.luminance = {.x = 0.5F, .y = 0.25F, .z = 0.25F}, .columns = columns, .rows = rows, .low = low, .high = high};
    const auto actual = test::metal::rgba32f_pass(image.gpu,
        {.entry = "tile_tones",
            .grid = image.extent,
            .buffers = {{.index = 0, .buffer = checked(image.gpu.upload(std::array{settings}))}},
            .textures = {{.index = 1, .texture = image.plane(input, width)}},
            .threadgroup = MTLSizeMake(16, 16, 1),
            .threadgroups = image.extent});
    std::ranges::for_each(std::views::indices(columns * rows), [&](std::size_t cell) {
        CAPTURE(low, high, cell);
        auto levels = std::views::indices(input.size())
                      | std::views::filter([&](std::size_t pixel) { return tile(pixel) == cell && input[pixel][3] > 0; })
                      | std::views::transform([&](std::size_t pixel) { return std::clamp(level(pixel), 0.0F, 1.0F); })
                      | std::ranges::to<std::vector>();
        std::ranges::sort(levels);
        const auto ranked = [&](float share) {
            const auto rank = static_cast<std::size_t>(std::ceil(share * static_cast<float>(levels.size())));
            const auto y = levels[std::max(1UZ, rank) - 1];
            return high - low >= 1 ? static_cast<double>(y) : std::pow(std::round(63 * std::pow(static_cast<double>(y), 1 / 2.2)) / 63, 2.2);
        };
        const auto expected = levels.empty() ? std::array<double, 4>{} : std::array{ranked(low), ranked(high), 0.0, 1.0};
        CHECK_THAT(actual[cell], Catch::Matchers::RangeEquals(expected, test::Tolerance{2e-6}));
    });
}

}
