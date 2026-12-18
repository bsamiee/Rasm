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
    const int phase = GENERATE(0, 1, 2, 3);
    CAPTURE(phase);
    const Image image{.extent = MTLSizeMake(width, height, 1)};
    const auto value = [](int x, int y) static {
        const int u = std::clamp(x, 0, width - 1);
        const int v = std::clamp(y, 0, height - 1);
        return u * u + 2 * v * v;
    };
    const auto integral = [&](auto transform) {
        const auto samples = std::views::indices((width + 1) * (height + 1)) | std::views::transform([&](int cell) {
            const int columns = cell % (width + 1);
            const int rows = cell / (width + 1);
            const auto terms = std::views::indices(columns * rows) | std::views::transform([&](int at) { return transform(value(at / rows, at % rows)); });
            const auto sum = static_cast<float>(std::ranges::fold_left(terms, 0, std::plus{}));
            return std::array{sum, 0.0F, 0.0F, sum};
        }) | std::ranges::to<std::vector>();
        return image.plane(samples, width + 1);
    };
    const auto reach = [=](int pixel) { return (pixel + phase) % 4; };
    const auto coverage = std::views::indices(width * height)
                          | std::views::transform([&](int pixel) { return std::array{(static_cast<float>(reach(pixel)) + 0.75F) / 4, 0.0F, 0.0F, 1.0F}; })
                          | std::ranges::to<std::vector>();
    const auto mask = image.plane(coverage, width);
    const auto original = std::views::indices(width * height) | std::views::transform([&](int pixel) {
        const auto color = static_cast<float>(value(pixel % width, pixel / width));
        return std::array{color, 0.0F, 0.0F, color};
    }) | std::ranges::to<std::vector>();
    const Kuwahara_quadrants_varied_parameters settings{.reach = {.coverage = {.handle = mask.gpuResourceID._impl}, .value = 4, .least = 0}, .finish = {}};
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
            const int sum = std::ranges::fold_left(samples, 0, std::plus{});
            const int squares = std::ranges::fold_left(samples, 0, [](int total, int sample) static { return total + sample * sample; });
            return std::pair{2 * (count * squares - sum * sum), static_cast<float>(sum) / static_cast<float>(count)};
        });
        const auto [variation, mean] = std::ranges::min(quadrants);
        CAPTURE(x, y, variation, mean);
        CHECK_THAT(actual[static_cast<std::size_t>(pixel)], Catch::Matchers::RangeEquals(std::array{mean, 0.0F, 0.0F, mean}, test::Tolerance{1e-5}));
    });
}

TEST_CASE("Circular sectors spread a point only within the local radius and preserve its coverage", "[gpu][optics]") {
    constexpr int side = 9;
    constexpr int center = side * side / 2;
    const Image image{.extent = MTLSizeMake(side, side, 1)};
    const auto input = std::views::indices(side * side)
                       | std::views::transform([](int pixel) static { return std::array{static_cast<float>(pixel == center), 0.5F, 0.0F, pixel == center ? 1.0F : 0.25F}; })
                       | std::ranges::to<std::vector>();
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

}
