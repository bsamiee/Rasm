#import <Metal/MTLTexture.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <array>
#include <cmath>
#include <limits>
#include <vector>

#include "graphics/imaging/depth/surface.hpp"
#include "metal/image.hpp"

extern "C" {
#include "graphics/viewport/tones.h"
}

namespace imaging {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr NSUInteger side = 32U;

auto relieved(const Image& image, viewport_relief relief, id<MTLTexture> positions, id<MTLTexture> depths = nil) -> std::vector<std::array<float, 4>> {
    relief.camera = {.camera = Surface{.image = image}.camera(), .depth = {.scale = 1, .offset = 0, .empty = 0, .reciprocal = 0}, .jitter = {}};
    return image.pass("viewport_relieved", {image.solid({0.5F, 0.5F, 0.5F, 1}, side, side), positions, nil, depths}, {image.uniform(relief)});
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A table is read by the lean of the normal, and its first and last colors belong to the ends of the range", "[gpu]") {
    with_image(4, 4, [](const Image& image) static {
        const Surface surface{.image = image};
        const std::array<std::array<float, 4>, 4> corners{{{0, 0, 0, 1}, {1, 0, 0, 1}, {0, 1, 0, 1}, {1, 1, 0, 1}}};
        const viewport_tone_table settings{
            .camera = {.camera = surface.camera(), .depth = {.scale = 1}, .jitter = {}},
            .across = {.tone = viewport_tone_right, .range = {-1, 1}},
            .down = {.tone = viewport_tone_up, .range = {1, -1}},
            .light = {.x = 0, .y = 0, .z = 1},
            .material = 1,
            .shininess = 1
        };
        const auto toned = [&](std::array<float, 4> normal) {
            const auto positions = surface.positions([](float, float) static { return -10.0F; });
            return image.pass("viewport_toned", {positions, image.solid(normal, 4, 4), image.plane(corners, 2)}, {image.uniform(settings)}).front();
        };
        const auto right = toned({0.6F, 0, 0.8F, 0});
        const auto top = toned({0, 0.6F, 0.8F, 0});
        CHECK_THAT(right[0], Catch::Matchers::WithinAbs(0.8, 0.01));
        CHECK_THAT(right[1], Catch::Matchers::WithinAbs(0.5, 0.01));
        CHECK_THAT(top[0], Catch::Matchers::WithinAbs(0.5, 0.01));
        CHECK_THAT(top[1], Catch::Matchers::WithinAbs(0.2, 0.01));
    });
}

TEST_CASE("Relief brightens a ridge, darkens a crease and leaves a slope alone, from positions or from depth", "[gpu]") {
    const auto [fold, slope] = GENERATE(table<float, float>({{-1, 0}, {1, 0}, {0, 0.8F}}));
    const auto stored = GENERATE(false, true);
    CAPTURE(fold, slope, stored);
    with_image(side, side, [=](const Image& image) {
        const Surface surface{.image = image};
        const auto height = [=](float x, float y) { return (fold * std::abs(x)) + (slope * y) - 10; };
        const auto positions = surface.positions(height);
        const auto depths = surface.plane([&](float x, float y) { return std::array{-height(x, y), 0.0F, 0.0F, 1.0F}; });
        const viewport_relief relief{.camera = {}, .ridge = 1, .valley = 1, .edge = 0, .reach = 1, .near_radius = 2, .far_radius = 2, .far_share = 0};
        const auto actual = relieved(image, relief, stored ? nil : positions, stored ? depths : nil);
        const auto middle = actual[(side / 2 * side) + (side / 2)][0];
        const auto away = actual[(side / 2 * side) + 6][0];
        CHECK((fold < 0 ? middle > 0.6F : fold > 0 ? middle < 0.4F : std::abs(middle - 0.5F) < 1e-3F));
        CHECK_THAT(away, Catch::Matchers::WithinAbs(0.5, 1e-3));
    });
}

TEST_CASE("An edge loses the stops it is set to behind a neighbor at half its distance", "[gpu]") {
    with_image(side, side, [](const Image& image) static {
        const auto positions = Surface{.image = image}.positions([](float x, float) static { return x < 0 ? -10.0F : -20.0F; });
        const viewport_relief relief{.camera = {}, .ridge = 0, .valley = 0, .edge = 2, .reach = std::numeric_limits<float>::infinity(), .near_radius = 1, .far_radius = 1, .far_share = 0};
        const auto actual = relieved(image, relief, positions);
        const auto behind = actual[(side / 2 * side) + (side / 2)][0];
        const auto front = actual[(side / 2 * side) + (side / 2) - 1][0];
        CHECK_THAT(behind, Catch::Matchers::WithinAbs(0.5 * std::exp2(-2 * 3.0 / 8), 1e-3));
        CHECK_THAT(front, Catch::Matchers::WithinAbs(0.5, 1e-4));
    });
}

}
