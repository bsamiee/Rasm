#import <Metal/MTLPixelFormat.h>
#import <Metal/MTLTexture.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "catch2/tolerance.hpp"
#include "metal/image.hpp"

extern "C" {
#include "graphics/imaging/optics/kuwahara.h"
}

namespace imaging {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

struct Brush {
    static constexpr auto side = 8UZ;
    static constexpr std::array paint{0.375F, 0.25F, 0.125F, 1.0F};

    static auto resolve(const Brush_resolve_parameters& settings, std::span<const std::array<float, 4>> source, std::array<float, 4> structure) {
        return with_image(side, side, [&](const Image& image) {
            constexpr auto coarse = side / 2;
            return image.pass("brush_resolve",
                {image.plane(source, side), image.solid(paint, coarse, coarse), image.solid(structure, coarse, coarse)},
                {image.uniform(settings), image.uniform(metal_grid_origin{})});
        });
    }
};

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Variable quadrants select the least variable clamped neighbourhood at each integer reach", "[gpu][optics]") {
    constexpr int width = 7;
    constexpr int height = 5;
    constexpr int maximum_reach = 9;
    with_image(width, height, [](const Image& image) static {
        const auto value = [](int x, int y) static {
            const int u = std::clamp(x, 0, width - 1);
            const int v = std::clamp(y, 0, height - 1);
            return (u * (u + 2)) + (v * (v + 3));
        };
        const auto color = [](int level) static { return std::array{static_cast<float>(level), 0.0F, 0.0F, static_cast<float>(level)}; };
        const auto integral = [&](auto transform) {
            return image.plane(width, height, [&](std::size_t x, std::size_t y) {
                const int columns = static_cast<int>(x) + 1;
                const int rows = static_cast<int>(y) + 1;
                const auto terms = std::views::indices(columns * rows) | std::views::transform([&](int at) { return transform(value(at / rows, at % rows)); });
                return color(std::ranges::fold_left(terms, 0, std::plus{}));
            });
        };
        const auto reach = [](std::size_t x, std::size_t y) static { return static_cast<int>((5 * (y * width + x) + 2 * y) % maximum_reach); };
        const auto mask = image.plane(width, height, [&](std::size_t x, std::size_t y) { return std::array{(static_cast<float>(reach(x, y)) + 0.75F) / maximum_reach, 0.0F, 0.0F, 1.0F}; });
        const auto original = image.plane(width, height, [&](std::size_t x, std::size_t y) { return color(value(static_cast<int>(x), static_cast<int>(y))); });
        const Kuwahara_quadrants_varied_parameters settings{.reach = {.coverage = std::bit_cast<metal_table_texture>(mask.gpuResourceID), .value = maximum_reach, .least = 0}, .finish = {}};
        const auto actual = image.pass("kuwahara_quadrants_varied", {integral(std::identity{}), integral([](int v) static { return v * v; }), original}, {image.uniform(settings)}, {mask});
        image.each_pixel(actual, [&](std::size_t x, std::size_t y, const auto& observed) {
            const int side = reach(x, y) + 1;
            const int count = side * side;
            const auto quadrant = [&](int dx, int dy) {
                const auto [sum, squares] = std::ranges::fold_left(std::views::indices(count), std::pair{0, 0}, [&](auto total, int offset) {
                    const int sample = value(static_cast<int>(x) + dx * (offset / side), static_cast<int>(y) + dy * (offset % side));
                    return std::pair{total.first + sample, total.second + sample * sample};
                });
                return std::pair{(count * squares) - (sum * sum), static_cast<double>(sum) / count};
            };
            const std::array quadrants{quadrant(-1, -1), quadrant(-1, 1), quadrant(1, -1), quadrant(1, 1)};
            const int variation = std::ranges::min(quadrants).first;
            CAPTURE(x, y, side, variation, observed);
            CHECK(std::ranges::any_of(quadrants, [&](const auto& candidate) {
                const auto [spread, mean] = candidate;
                return spread == variation && Catch::Matchers::RangeEquals(std::array{mean, 0.0, 0.0, mean}, test::Tolerance{1e-5}).match(observed);
            }));
        });
    });
}

TEST_CASE("Box moments average and square the clamped window at the deepest reach a host allows", "[gpu][optics]") {
    const auto square_values = GENERATE(0U, 1U);
    const auto [across, down] = GENERATE(table<std::int32_t, std::int32_t>({{1, 0}, {0, 1}}));
    CAPTURE(square_values, across, down);
    constexpr auto side = 2UZ;
    with_image(side, side, [&](const Image& image) {
        constexpr auto input = [] static {
            std::array<std::array<float, 4>, side * side> pixels{};
            pixels.fill({0.5F, 0.5F, 0.5F, 0.5F});
            return pixels;
        }();
        const auto values = image.plane(input, side);
        const auto previous = square_values != 0U ? values : image.solid({0.25F, 0.25F, 0.25F, 0.25F}, side, side);
        const auto squares = checked(image.gpu.texture(image.extent, MTLPixelFormatRGBA32Float, MTLTextureUsageShaderWrite, std::as_bytes(std::span{input})));
        const Box_moments_parameters window{.reach = static_cast<std::int32_t>(Image::table_width - 1U), .across = across, .down = down, .square_values = square_values};
        const auto means = image.pass("box_moments", {squares, values, previous}, {image.uniform(window), image.uniform(metal_grid_origin{})});
        const auto moments = checked(image.gpu.read_texture<std::array<float, 4>>(squares));
        const auto channels = input.size() * input.front().size();
        CHECK_THAT(means | std::views::join, Catch::Matchers::RangeEquals(std::views::repeat(0.5F, channels), test::Tolerance{1e-6}));
        CHECK_THAT(moments | std::views::join, Catch::Matchers::RangeEquals(std::views::repeat(0.25F, channels), test::Tolerance{1e-6}));
    });
}

TEST_CASE("Circular sectors spread a point only within the local radius and preserve its coverage", "[gpu][optics]") {
    constexpr int side = 9;
    with_image(side, side, [](const Image& image) static {
        const auto point = [](std::size_t x, std::size_t y) static {
            const bool center = x == side / 2 && y == side / 2;
            const float alpha = center ? 1.0F : 0.25F;
            return std::array{static_cast<float>(center), 0.5F * alpha, 0.0F, alpha};
        };
        const auto mask = image.plane(side, 1, [](std::size_t x, std::size_t) static { return std::array{static_cast<float>(x >= side / 2), 0.0F, 0.0F, 1.0F}; });
        const Kuwahara_sectors_parameters settings{
            .radius = {.coverage = std::bit_cast<metal_table_texture>(mask.gpuResourceID), .value = 2.25F, .least = 0}, .sharpness = 1, .eccentricity = 0, .finish = {}
        };
        const auto actual = image.pass("kuwahara_sectors", {image.plane(side, side, point), image.solid({}, side, side)}, {image.uniform(settings), image.uniform(metal_grid_origin{})}, {mask});
        image.each_pixel(actual, [&](std::size_t column, std::size_t row, const std::array<float, 4>& texel) {
            const int x = static_cast<int>(column) - side / 2;
            const int y = static_cast<int>(row) - side / 2;
            const auto source = point(column, row);
            CAPTURE(x, y);
            CHECK((texel[0] > 0) == (x >= 0 && static_cast<float>(x * x + y * y) <= settings.radius.value * settings.radius.value));
            CHECK(texel[0] < 1);
            CHECK_THAT(std::span{texel}.last<3>(), Catch::Matchers::RangeEquals(std::span{source}.last<3>(), test::Tolerance{1e-6}));
        });
    });
}

TEST_CASE_METHOD(Brush, "Canvas weave adds relief to a flat painted field only when both yarn spacings resolve", "[gpu][optics]") {
    const auto [ratio, visible] = GENERATE(table<float, bool>({{0.25F, false}, {0.5F, true}, {1.0F, true}}));
    const float rotation = GENERATE(0.0F, 0.7F);
    CAPTURE(ratio, rotation);
    const auto source = std::views::indices(side * side) | std::views::transform([](std::size_t pixel) static {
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
        .length = side,
        .bristle = 1
    };
    const auto actual = resolve(brush, source, {});
    std::ranges::for_each(std::views::enumerate(std::views::zip(source, actual)), [&](const auto& indexed) {
        const auto& [pixel, samples] = indexed;
        const auto& [input, output] = samples;
        CAPTURE(pixel);
        const float gain = visible ? output[0] / paint[0] : input[3];
        CHECK_THAT(output, Catch::Matchers::RangeEquals(std::array{gain * paint[0], gain * paint[1], gain * paint[2], input[3]}, test::Tolerance{1e-6}));
    });
    const auto [dark, light] = std::ranges::minmax(actual | std::views::transform([](const auto& pixel) static { return pixel[0] / pixel[3]; }));
    CHECK((light - dark > 1e-2F) == visible);
}

TEST_CASE_METHOD(Brush, "Brush relief along coherent flow scales the painted colour within the impasto gain without shifting its hue", "[gpu][optics]") {
    const Brush_resolve_parameters brush{.finish = {}, .impasto = 2, .length = side, .bristle = 1};
    const auto actual = resolve(brush, std::vector(side * side, paint), {1.0F, 0.0F, 0.0F, 0.0F});
    const auto gains = actual | std::views::transform([](const auto& texel) static { return texel[0] / paint[0]; });
    std::ranges::for_each(std::views::zip(actual, gains), [](const auto& pair) static {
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
