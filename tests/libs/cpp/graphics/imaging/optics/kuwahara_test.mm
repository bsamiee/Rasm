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
#include <functional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "../image.hpp"
#include "catch2/tolerance.hpp"

extern "C" {
#include "graphics/imaging/optics/kuwahara.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Variable quadrants select the least variable clamped neighbourhood at each integer reach", "[gpu][optics]") {
    constexpr int width = 7;
    constexpr int height = 5;
    const Image image{.extent = MTLSizeMake(width, height, 1)};
    const auto value = [](int x, int y) static {
        const int u = std::clamp(x, 0, width - 1);
        const int v = std::clamp(y, 0, height - 1);
        return (u * (u + 2)) + (v * (v + 3));
    };
    const auto integral = [&](auto transform) {
        const auto sums = std::views::indices(width * height) | std::views::transform([&](int cell) {
            const int columns = cell % width + 1;
            const int rows = cell / width + 1;
            const auto terms = std::views::indices(columns * rows) | std::views::transform([&](int at) { return transform(value(at / rows, at % rows)); });
            const auto sum = static_cast<float>(std::ranges::fold_left(terms, 0, std::plus{}));
            return std::array{sum, 0.0F, 0.0F, sum};
        }) | std::ranges::to<std::vector>();
        return image.plane(sums, width);
    };
    constexpr float maximum_reach = 9;
    const auto reach = [](int pixel) static { return (5 * pixel + 2 * (pixel / width)) % static_cast<int>(maximum_reach); };
    const auto coverage = std::views::indices(width * height)
                          | std::views::transform([&](int pixel) { return std::array{(static_cast<float>(reach(pixel)) + 0.75F) / maximum_reach, 0.0F, 0.0F, 1.0F}; })
                          | std::ranges::to<std::vector>();
    const auto mask = image.plane(coverage, width);
    const auto original = std::views::indices(width * height) | std::views::transform([&](int pixel) {
        const auto color = static_cast<float>(value(pixel % width, pixel / width));
        return std::array{color, 0.0F, 0.0F, color};
    }) | std::ranges::to<std::vector>();
    const Kuwahara_quadrants_varied_parameters settings{.reach = {.coverage = {.handle = mask.gpuResourceID._impl}, .value = maximum_reach, .least = 0}, .finish = {}};
    const auto actual = test::metal::rgba32f_pass(image.gpu,
        {.entry = "kuwahara_quadrants_varied",
            .grid = image.extent,
            .buffers = {{.index = 0, .buffer = checked(image.gpu.upload(std::array{settings}))}},
            .textures = {{.index = 1, .texture = integral(std::identity{})}, {.index = 2, .texture = integral([](int v) { return v * v; })}, {.index = 3, .texture = image.plane(original, width)}},
            .indirect_resources = {mask}});
    std::ranges::for_each(std::views::indices(width * height), [&](int pixel) {
        const int x = pixel % width;
        const int y = pixel / width;
        const int side = reach(pixel) + 1;
        const int count = side * side;
        constexpr std::array signs{-1, 1};
        const auto quadrants = std::views::indices(signs.size() * signs.size()) | std::views::transform([&](std::size_t direction) {
            const int dx = signs[direction / signs.size()];
            const int dy = signs[direction % signs.size()];
            const auto samples = std::views::indices(count) | std::views::transform([&](int offset) { return value(x + dx * (offset / side), y + dy * (offset % side)); });
            const auto [sum, squares] = std::ranges::fold_left(samples, std::pair{0, 0}, [](auto total, int sample) static { return std::pair{total.first + sample, total.second + sample * sample}; });
            return std::pair{(count * squares) - (sum * sum), static_cast<double>(sum) / count};
        });
        const int variation = std::ranges::min(quadrants).first;
        const auto& observed = actual[static_cast<std::size_t>(pixel)];
        CAPTURE(x, y, variation, observed);
        CHECK(std::ranges::any_of(quadrants, [&](const auto& candidate) {
            const auto [spread, mean] = candidate;
            return spread == variation && Catch::Matchers::RangeEquals(std::array{mean, 0.0, 0.0, mean}, test::Tolerance{1e-5}).match(observed);
        }));
    });
}

TEST_CASE("Box moments average and square the clamped window at the deepest reach a host allows", "[gpu][optics]") {
    const auto square_values = GENERATE(0U, 1U);
    const auto [across, down] = GENERATE(table<std::int32_t, std::int32_t>({{1, 0}, {0, 1}}));
    CAPTURE(square_values, across, down);
    const Image image{.extent = MTLSizeMake(2, 2, 1)};
    const auto field = [&](float level) { return image.plane(std::vector(4, std::array{level, level, level, level}), 2); };
    const std::array written{
        checked(image.gpu.texture(image.extent, MTLPixelFormatRGBA32Float, MTLTextureUsageShaderWrite)), checked(image.gpu.texture(image.extent, MTLPixelFormatRGBA32Float, MTLTextureUsageShaderWrite))
    };
    const Box_moments_parameters window{.reach = 16383, .across = across, .down = down, .square_values = square_values};
    const test::metal::Dispatch moments{
        .entry = "box_moments",
        .grid = image.extent,
        .buffers = {{.index = 0, .buffer = checked(image.gpu.upload(std::array{window}))}, {.index = 1, .buffer = checked(image.gpu.upload(std::array{metal_grid_origin{}}))}},
        .textures = {{.index = 0, .texture = written[0]}, {.index = 1, .texture = written[1]}, {.index = 2, .texture = field(0.5F)}, {.index = 3, .texture = field(0.25F)}}
    };
    const auto planes = checked(image.gpu.run(std::array{Step{moments}}).and_then([&](const test::metal::Commit_timing&) {
        return test::metal::collected(written | std::views::transform([&](id<MTLTexture> plane) { return image.gpu.read_texture<std::array<float, 4>>(plane); }));
    }));
    std::ranges::for_each(std::views::zip(planes, std::array{0.5F, 0.25F}), [](const auto& plane) {
        const auto& [texels, level] = plane;
        std::ranges::for_each(texels, [&](const std::array<float, 4>& texel) { CHECK_THAT(texel, Catch::Matchers::RangeEquals(std::array{level, level, level, level}, test::Tolerance{1e-6})); });
    });
}

TEST_CASE("Circular sectors spread a point only within the local radius and preserve its coverage", "[gpu][optics]") {
    constexpr int side = 9;
    constexpr int center = side * side / 2;
    const Image image{.extent = MTLSizeMake(side, side, 1)};
    const auto input = std::views::indices(side * side) | std::views::transform([](int pixel) static {
        const float alpha = pixel == center ? 1.0F : 0.25F;
        return std::array{static_cast<float>(pixel == center), 0.5F * alpha, 0.0F, alpha};
    }) | std::ranges::to<std::vector>();
    const auto samples =
        std::views::indices(side) | std::views::transform([](int x) static { return std::array{static_cast<float>(x >= side / 2), 0.0F, 0.0F, 1.0F}; }) | std::ranges::to<std::vector>();
    const auto mask = image.plane(samples, side);
    const Kuwahara_sectors_parameters settings{.radius = {.coverage = {.handle = mask.gpuResourceID._impl}, .value = 2.25F, .least = 0}, .sharpness = 1, .eccentricity = 0, .finish = {}};
    const auto actual = test::metal::rgba32f_pass(image.gpu,
        {.entry = "kuwahara_sectors",
            .grid = image.extent,
            .buffers = {{.index = 0, .buffer = checked(image.gpu.upload(std::array{settings}))}, {.index = 1, .buffer = checked(image.gpu.upload(std::array{metal_grid_origin{}}))}},
            .textures = {{.index = 1, .texture = image.plane(input, side)}, {.index = 2, .texture = image.plane(std::vector(input.size(), std::array<float, 4>{}), side)}},
            .indirect_resources = {mask}});
    std::ranges::for_each(std::views::indices(input.size()), [&](std::size_t pixel) {
        const int x = static_cast<int>(pixel % side) - side / 2;
        const int y = static_cast<int>(pixel / side) - side / 2;
        CAPTURE(x, y);
        CHECK((actual[pixel][0] > 0) == (x >= 0 && x * x + y * y <= 5));
        CHECK(actual[pixel][0] < 1);
        CHECK_THAT(std::span{actual[pixel]}.last<3>(), Catch::Matchers::RangeEquals(std::span{input[pixel]}.last<3>(), test::Tolerance{1e-6}));
    });
}

TEST_CASE("Canvas weave adds relief to a flat painted field only when both yarn spacings resolve", "[gpu][optics]") {
    constexpr int side = 8;
    const auto [ratio, visible] = GENERATE(table<float, bool>({{0.25F, false}, {0.5F, true}, {1.0F, true}}));
    const float rotation = GENERATE(0.0F, 0.7F);
    CAPTURE(ratio, rotation);
    const Image image{.extent = MTLSizeMake(side, side, 1)};
    constexpr std::array paint{0.375F, 0.25F, 0.125F, 1.0F};
    const auto source = std::views::indices(side * side) | std::views::transform([](int pixel) static {
        const auto shade = static_cast<float>(pixel) / (side * side);
        return std::array{shade, 1 - shade, 0.5F * shade, 0.25F + (0.5F * shade)};
    }) | std::ranges::to<std::vector>();
    const Brush_resolve_parameters brush{
        .finish =
            {.hold = 0,
                .low = 0,
                .high = 0,
                .relief = 0.5F,
                .pitch = side,
                .weave = {.rotation = rotation, .pitch_ratio = ratio, .raised_yarn = 1, .recessed_yarn = 0, .slub = 0, .tooth = 0, .seed = 0}},
        .impasto = 1,
        .length = 8,
        .bristle = 1
    };
    const auto actual = test::metal::rgba32f_pass(image.gpu,
        {.entry = "brush_resolve",
            .grid = image.extent,
            .buffers = {{.index = 0, .buffer = checked(image.gpu.upload(std::array{brush}))}, {.index = 1, .buffer = checked(image.gpu.upload(std::array{metal_grid_origin{}}))}},
            .textures = {
                {.index = 1, .texture = image.plane(source, side)},
                {.index = 2, .texture = image.plane(std::vector(16, paint), 4)},
                {.index = 3, .texture = image.plane(std::vector(16, std::array<float, 4>{}), 4)}
            }});
    std::ranges::for_each(std::views::indices(source.size()), [&](std::size_t pixel) {
        CAPTURE(pixel);
        const float gain = visible ? actual[pixel][0] / paint[0] : source[pixel][3];
        CHECK_THAT(actual[pixel], Catch::Matchers::RangeEquals(std::array{gain * paint[0], gain * paint[1], gain * paint[2], source[pixel][3]}, test::Tolerance{1e-6}));
    });
    const auto [dark, light] = std::ranges::minmax(actual | std::views::transform([](const auto& pixel) { return pixel[0] / pixel[3]; }));
    CHECK((light - dark > 1e-2F) == visible);
}

TEST_CASE("Brush relief along coherent flow scales the painted colour within the impasto gain without shifting its hue", "[gpu][optics]") {
    constexpr std::size_t side = 8;
    const Image image{.extent = MTLSizeMake(side, side, 1)};
    constexpr std::array paint{0.375F, 0.25F, 0.125F, 1.0F};
    const Brush_resolve_parameters brush{.finish = {}, .impasto = 2, .length = 8, .bristle = 1};
    const auto actual = test::metal::rgba32f_pass(image.gpu,
        {.entry = "brush_resolve",
            .grid = image.extent,
            .buffers = {{.index = 0, .buffer = checked(image.gpu.upload(std::array{brush}))}, {.index = 1, .buffer = checked(image.gpu.upload(std::array{metal_grid_origin{}}))}},
            .textures = {
                {.index = 1, .texture = image.plane(std::vector(side * side, paint), side)},
                {.index = 2, .texture = image.plane(std::vector(16, paint), 4)},
                {.index = 3, .texture = image.plane(std::vector(16, std::array{1.0F, 0.0F, 0.0F, 0.0F}), 4)}
            }});
    const auto gains = actual | std::views::transform([&](const std::array<float, 4>& texel) { return texel[0] / paint[0]; }) | std::ranges::to<std::vector>();
    std::ranges::for_each(std::views::zip(actual, gains), [&](const auto& pair) {
        const auto& [texel, gain] = pair;
        CAPTURE(gain);
        CHECK(gain >= 0.5F);
        CHECK(gain <= 2.0F);
        CHECK_THAT(texel, Catch::Matchers::RangeEquals(std::array{gain * paint[0], gain * paint[1], gain * paint[2], paint[3]}, test::Tolerance{1e-6}));
    });
    const auto [least, most] = std::ranges::minmax(gains);
    CHECK(most - least > 1e-2F);
}

}
