#import <Metal/MTLPixelFormat.h>
#import <Metal/MTLTexture.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <array>
#include <cmath>
#include <concepts>
#include <functional>
#include <numbers>
#include <ranges>
#include <span>
#include <vector>

#include "graphics/imaging/depth/surface.hpp"
#include "metal/image.hpp"

extern "C" {
#include "graphics/shading/light/sources.h"
#include "graphics/viewport/measures.h"
#include "graphics/viewport/view.h"
}

namespace imaging {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr NSUInteger side = 32U;

struct Pictures {
    id<MTLTexture> _Nullable normals = nil;
    id<MTLTexture> _Nullable identities = nil;
    id<MTLTexture> _Nullable scene = nil;
};

auto measured(const Image& image, viewport_reading reading, id<MTLTexture> positions, const Pictures& pictures = {}) -> std::vector<std::array<float, 4>> {
    const viewport_measure settings{
        .camera = {.camera = Surface{.image = image}.camera(), .depth = {.scale = 1}, .jitter = {}},
        .reading = reading,
        .axis = {.x = 0, .y = 0, .z = 1},
        .north = {.x = 0, .y = 1, .z = 0},
        .origin = {.x = 0, .y = 0, .z = -10},
        .tolerance = 0.01F,
        .reach = 0.3F
    };
    return image.pass("viewport_measured", {positions, pictures.normals, pictures.scene, nil, pictures.identities}, {image.uniform(settings)});
}

auto numbered(const Image& image, std::invocable<NSUInteger> auto object) -> id<MTLTexture> {
    const auto packed = std::views::indices(side * side) | std::views::transform([&](NSUInteger at) {
        const simd_uint2 held = viewport_identity_packed({.object = std::invoke(object, at % side), .material = 1, .cut = 0});
        return std::array{held.x, held.y};
    }) | std::ranges::to<std::vector>();
    return checked(image.gpu.texture(MTLSizeMake(side, side, 1), MTLPixelFormatRG32Uint, MTLTextureUsageShaderRead, std::as_bytes(std::span{packed})));
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A slope reads its angle and heading, and flat ground has no heading", "[gpu]") {
    const auto rise = GENERATE(0.0F, 0.5F, 2.0F);
    CAPTURE(rise);
    with_image(side, side, [rise](const Image& image) {
        const auto positions = Surface{.image = image}.positions([rise](float x, float) { return (rise * x) - 10; });
        const auto angles = measured(image, viewport_reading_angle, positions);
        const auto headings = measured(image, viewport_reading_heading, positions);
        const auto heights = measured(image, viewport_reading_height, positions);
        image.each_pixel(angles, [&](NSUInteger x, NSUInteger y, const std::array<float, 4>& texel) {
            CAPTURE(x, y);
            CHECK_THAT(texel[0], Catch::Matchers::WithinAbs(std::atan(rise), 1e-4));
            CHECK(texel[1] == 1.0F);
            const float heading = headings[(y * side) + x][0];
            CHECK((rise == 0 ? std::isnan(heading) : std::abs(heading - (std::numbers::pi_v<float> / 2)) < 1e-4F));
            CHECK_THAT(heights[(y * side) + x][0], Catch::Matchers::WithinAbs(rise * Surface{.image = image}.x(x), 1e-4));
        });
    });
}

TEST_CASE("A normal keeps the side it was drawn on where it leans past the eye, and turns where the back is seen", "[gpu]") {
    const auto [slope, normal, angle] = GENERATE(table<float, std::array<float, 4>, double>(
        {{20, {-0.9998F, 0, -0.02F, 0}, (std::numbers::pi / 2) + 0.02},
            {0, {0, 0, -1, 0}, 0},
            {1, {std::numbers::sqrt2_v<float> / 2, 0, -std::numbers::sqrt2_v<float> / 2, 0}, std::numbers::pi / 4}}));
    CAPTURE(slope, angle);
    with_image(side, side, [slope, normal, angle](const Image& image) {
        const auto positions = Surface{.image = image}.positions([slope](float x, float) { return (slope * x) - 100; });
        const auto angles = measured(image, viewport_reading_angle, positions, {.normals = image.solid(normal, side, side)});
        image.each_pixel(angles, [&](NSUInteger x, NSUInteger y, const std::array<float, 4>& texel) {
            CAPTURE(x, y);
            CHECK_THAT(texel[0], Catch::Matchers::WithinAbs(angle, 1e-3));
        });
    });
}

TEST_CASE("Two objects that meet read their own slope and no bend up to the border, down to a sliver of one pixel", "[gpu]") {
    constexpr NSUInteger sliver = 20U;
    with_image(side, side, [](const Image& image) static {
        const Surface surface{.image = image};
        const auto column = [&](float x) { return static_cast<NSUInteger>(std::lround((x / surface.pitch) + (static_cast<float>(side) / 2) - 0.5F)); };
        const auto object = [](NSUInteger x) static { return x == sliver ? 3U : x < side / 2 ? 1U : 2U; };
        const auto positions = surface.positions([&](float x, float y) {
            const auto held = object(column(x));
            return held == 1U ? -10.0F : held == 2U ? (0.5F * x) - 10 : (0.5F * y) - 8;
        });
        const auto identities = numbered(image, object);
        const auto angles = measured(image, viewport_reading_angle, positions, {.identities = identities});
        const auto bends = measured(image, viewport_reading_curvature, positions, {.identities = identities});
        image.each_pixel(angles, [&](NSUInteger x, NSUInteger y, const std::array<float, 4>& texel) {
            CAPTURE(x, y);
            CHECK_THAT(texel[0], Catch::Matchers::WithinAbs(x < side / 2 ? 0 : std::atan(0.5), 1e-4));
            CHECK_THAT(bends[(y * side) + x][0], Catch::Matchers::WithinAbs(0, 1e-3));
        });
    });
}

TEST_CASE("A part reads how far it lies behind the scene and nothing where it stands in front, wherever a parallel view stands", "[gpu]") {
    const auto away = GENERATE(10.0F, 1000.0F);
    CAPTURE(away);
    with_image(side, side, [away](const Image& image) {
        const Surface surface{.image = image};
        const auto part = surface.positions([away](float, float) { return -away - 2; });
        const auto scene = surface.positions([away](float x, float) { return x < 0 ? -away : -away - 4; });
        image.each_pixel(measured(image, viewport_reading_hidden, part, {.scene = scene}), [&](NSUInteger x, NSUInteger y, const std::array<float, 4>& texel) {
            CAPTURE(x, y);
            CHECK((surface.x(x) < 0 ? std::abs(texel[0] - 2) < 1e-3F : std::isnan(texel[0])));
        });
    });
}

TEST_CASE("A cylinder reads one over its radius, below zero from inside, and a tilted plane reads none", "[gpu]") {
    constexpr float radius = 4;
    const auto [bend, tilt] = GENERATE(table<float, float>({{1, 0}, {-1, 0}, {0, 0.7F}}));
    CAPTURE(bend, tilt);
    with_image(side, side, [bend, tilt](const Image& image) {
        const Surface surface{.image = image};
        const auto positions = surface.positions([=](float x, float y) { return (bend * std::sqrt((radius * radius) - (x * x))) + (tilt * y) - 10; });
        const auto normals = surface.plane([=](float x, float) {
            const float lean = bend * x / radius;
            const float length = std::hypot(1.0F, tilt);
            return std::array{lean, -tilt / length, std::sqrt(1 - (lean * lean)) / length, 0.0F};
        });
        const auto bent = measured(image, viewport_reading_curvature, positions, {.normals = normals});
        image.each_pixel(bent, [&](NSUInteger x, NSUInteger y, const std::array<float, 4>& texel) {
            const bool inside = x > 4 && x < side - 5 && y > 4 && y < side - 5;
            CAPTURE(x, y);
            CHECK((!inside || std::abs(texel[0] - (bend / radius)) < 0.05F / radius));
        });
    });
}

TEST_CASE("Light over flat ground is 1 on the flat and rises as a slope turns to the lamp", "[gpu]") {
    const auto aspect = GENERATE(0.0F, 1.0F);
    CAPTURE(aspect);
    with_image(side, side, [aspect](const Image& image) {
        const Surface surface{.image = image};
        constexpr float diagonal = std::numbers::sqrt2_v<float> / 2;
        const metal_light sun{.shape = metal_light_shape_distant, .center = {.x = diagonal, .y = 0, .z = diagonal}, .angular_radius = 0.001F, .radiance = {.x = 1000, .y = 1000, .z = 1000}};
        const viewport_light settings{.camera = {.camera = surface.camera(), .depth = {.scale = 1}, .jitter = {}}, .ground = {.x = 0, .y = 0, .z = 1}, .ambient = 0, .aspect = aspect, .lamps = 1};
        const auto lit = [&](std::array<float, 4> normal) {
            const auto positions = surface.positions([](float, float) static { return -10.0F; });
            return image.pass("viewport_lit", {positions, image.solid(normal, side, side)}, {image.uniform(settings), image.uniform(sun)}).front()[0];
        };
        CHECK_THAT(lit({0, 0, 1, 0}), Catch::Matchers::WithinAbs(1.0, 1e-3));
        CHECK_THAT(lit({diagonal, 0, diagonal, 0}), Catch::Matchers::WithinAbs(std::numbers::sqrt2, 1e-2));
        CHECK_THAT(lit({0, diagonal, diagonal, 0}), Catch::Matchers::WithinAbs(aspect * diagonal, 1e-2));
    });
}

}
