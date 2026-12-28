#import <Metal/MTLPixelFormat.h>
#import <Metal/MTLTexture.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <ranges>
#include <span>
#include <vector>

#include "metal/image.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/painting/kuwahara.h"
#include "graphics/imaging/painting/region_mask.h"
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
            return image.pass("brush_resolve", {image.plane(source, side), image.solid(paint, coarse, coarse), image.solid(structure, coarse, coarse)}, {image.uniform(settings)});
        });
    }
};

}

// --- [TESTS] ---------------------------------------------------------------------------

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
        const auto actual = image.pass("kuwahara_sectors",
            {image.plane(side, side, point), image.solid({}, side, side)},
            {image.uniform(settings)},
            {mask},
            {},
            {{.index = region_constant_numbers, .value = 0U}, {.index = region_constant_labels, .value = 0U}});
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
