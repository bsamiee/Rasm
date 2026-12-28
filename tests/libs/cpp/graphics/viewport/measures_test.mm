#import <Metal/MTLTexture.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <array>
#include <cmath>
#include <numbers>
#include <vector>

#include "graphics/imaging/depth/surface.hpp"
#include "metal/image.hpp"

extern "C" {
#include "graphics/shading/light/sources.h"
#include "graphics/viewport/measures.h"
}

namespace imaging {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr NSUInteger side = 32U;

auto measured(const Image& image, viewport_reading reading, id<MTLTexture> positions, id<MTLTexture> normals = nil, id<MTLTexture> scene = nil) -> std::vector<std::array<float, 4>> {
    const viewport_measure settings{
        .camera = {.camera = Surface{.image = image}.camera(), .depth = {.scale = 1}, .jitter = {}},
        .reading = reading,
        .axis = {.x = 0, .y = 0, .z = 1},
        .north = {.x = 0, .y = 1, .z = 0},
        .origin = {.x = 0, .y = 0, .z = -10},
        .tolerance = 0.01F,
        .reach = 0.3F,
        .faceted = 0
    };
    return image.pass("viewport_measured", {positions, normals, scene}, {image.uniform(settings)});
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

TEST_CASE("A part reads how far it lies behind the scene and nothing where it stands in front", "[gpu]") {
    with_image(side, side, [](const Image& image) static {
        const Surface surface{.image = image};
        const auto part = surface.positions([](float, float) static { return -12.0F; });
        const auto scene = surface.positions([](float x, float) static { return x < 0 ? -10.0F : -14.0F; });
        image.each_pixel(measured(image, viewport_reading_hidden, part, nil, scene), [&](NSUInteger x, NSUInteger y, const std::array<float, 4>& texel) {
            CAPTURE(x, y);
            CHECK((surface.x(x) < 0 ? std::abs(texel[0] - 2) < 1e-4F : std::isnan(texel[0])));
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
        const auto bent = measured(image, viewport_reading_curvature, positions, normals);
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
