#import <Metal/MTLTexture.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <array>
#include <cmath>
#include <limits>
#include <span>
#include <vector>

#include "graphics/imaging/depth/surface.hpp"
#include "metal/image.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/viewport/tones.h"
#include "graphics/viewport/view.h"
}

namespace imaging {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr NSUInteger side = 32U;
constexpr viewport_relief edge{.camera = {}, .ridge = 0, .valley = 0, .edge = 2, .reach = std::numeric_limits<float>::infinity(), .near_radius = 1, .far_radius = 1, .far_share = 0};

auto relieved(const Image& image, viewport_relief relief, id<MTLTexture> positions, id<MTLTexture> depths = nil, bool perspective = false) -> std::vector<std::array<float, 4>> {
    relief.camera = {.camera = Surface{.image = image}.camera(), .depth = {.scale = 1, .offset = 0, .empty = 0, .reciprocal = perspective ? 1U : 0U}, .jitter = {}};
    relief.camera.camera.lens.kind = perspective ? shading_camera_projection_rectilinear : shading_camera_projection_orthographic;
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
            return image.pass("viewport_toned", {positions, image.solid(normal, 4, 4), image.plane(corners, 2)}, {image.uniform(settings), image.uniform(std::array{1.0F, 1.0F, 1.0F, 1.0F})})
                .front();
        };
        const auto right = toned({0.6F, 0, 0.8F, 0});
        const auto top = toned({0, 0.6F, 0.8F, 0});
        CHECK_THAT(right[0], Catch::Matchers::WithinAbs(0.8, 0.01));
        CHECK_THAT(right[1], Catch::Matchers::WithinAbs(0.5, 0.01));
        CHECK_THAT(top[0], Catch::Matchers::WithinAbs(0.5, 0.01));
        CHECK_THAT(top[1], Catch::Matchers::WithinAbs(0.2, 0.01));
    });
}

TEST_CASE("Without a table a surface shows the color of its material, dimmed as it turns from the eye", "[gpu]") {
    with_image(4, 4, [](const Image& image) static {
        const Surface surface{.image = image};
        const auto positions = surface.positions([](float, float) static { return -10.0F; });
        const simd_uint2 second = viewport_identity_packed({.object = 9, .material = 1, .cut = 0});
        const std::vector packed(16, std::array{second.x, second.y});
        const auto identities = checked(image.gpu.texture(MTLSizeMake(4, 4, 1), MTLPixelFormatRG32Uint, MTLTextureUsageShaderRead, std::as_bytes(std::span{packed})));
        const std::array<std::array<float, 4>, 2> colors{{{1, 0, 0, 1}, {0.2F, 0.4F, 0.8F, 0.5F}}};
        const auto shown = [&](packed_float2 range) {
            const viewport_tone_table settings{
                .camera = {.camera = surface.camera(), .depth = {.scale = 1}, .jitter = {}},
                .across = {.tone = viewport_tone_facing, .range = range},
                .down = {.tone = viewport_tone_facing, .range = range},
                .light = {.x = 0, .y = 0, .z = 1},
                .material = 1,
                .shininess = 1,
                .colors = 2
            };
            return image.pass("viewport_toned", {positions, image.solid({0.6F, 0, 0.8F, 0}, 4, 4), nil, nil, nil, identities}, {image.uniform(settings), checked(image.gpu.upload(colors))}).front();
        };
        CHECK_THAT(shown({-1, -1}), Catch::Matchers::RangeEquals(std::array{0.1F, 0.2F, 0.4F, 0.5F}, test::Tolerance{.absolute = 1e-4}));
        CHECK_THAT(shown({0, 1}), Catch::Matchers::RangeEquals(std::array{0.08F, 0.16F, 0.32F, 0.5F}, test::Tolerance{.absolute = 1e-4}));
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

TEST_CASE("An edge loses its stops behind a neighbor at half its distance, or in a parallel view the height of the picture in front", "[gpu]") {
    const auto [near, far, perspective] = GENERATE(table<float, float, bool>({{10, 20, true}, {10, 13.2F, false}, {1000, 1003.2F, false}}));
    CAPTURE(near, far, perspective);
    with_image(side, side, [=](const Image& image) {
        const auto positions = Surface{.image = image}.positions([=](float x, float) { return x < 0 ? -near : -far; });
        const auto actual = relieved(image, edge, positions, nil, perspective);
        const auto behind = actual[(side / 2 * side) + (side / 2)][0];
        const auto front = actual[(side / 2 * side) + (side / 2) - 1][0];
        CHECK_THAT(behind, Catch::Matchers::WithinAbs(0.5 * std::exp2(-2 * 3.0 / 8), 1e-3));
        CHECK_THAT(front, Catch::Matchers::WithinAbs(0.5, 1e-4));
    });
}

TEST_CASE("An edge leaves a floor seen at a glancing angle as it was", "[gpu]") {
    with_image(side, side, [](const Image& image) static {
        const auto positions = Surface{.image = image}.positions([](float, float y) static { return (-8 * y) - 100; });
        const auto actual = relieved(image, edge, positions);
        image.each_pixel(actual, [&](NSUInteger x, NSUInteger y, const std::array<float, 4>& texel) {
            CAPTURE(x, y);
            CHECK((x == 0 || y == 0 || x == side - 1 || y == side - 1 || std::abs(texel[0] - 0.5F) < 1e-3F));
        });
    });
}

}
