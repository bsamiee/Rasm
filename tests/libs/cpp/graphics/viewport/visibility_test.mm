#import <Metal/MTLPixelFormat.h>
#import <Metal/MTLTexture.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <numbers>
#include <ranges>
#include <span>

#include "graphics/imaging/depth/surface.hpp"
#include "metal/image.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/viewport/visibility.h"
}

namespace imaging {

// --- [VALUES] --------------------------------------------------------------------------

constexpr float diagonal = std::numbers::sqrt2_v<float> / 2;

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto occlusion = [](const Image& image, auto elevation, id<MTLTexture> normals, bool from_depth = false) static {
    const Surface surface{.image = image};
    const auto positions = surface.positions([&](float x, float y) { return elevation(x, y) - 10; });
    const auto depths = surface.plane([&](float x, float y) { return std::array{10 - elevation(x, y), 0.0F, 0.0F, 1.0F}; });
    const viewport_occlusion settings{
        .camera = {.camera = surface.camera(), .depth = {.scale = 1}, .jitter = {}}, .occlusion = {.radius = 0.8F, .thickness = 0.8F, .power = 1, .slices = 16, .steps = 32, .seed = 7, .frame = 0}
    };
    return image.pass("viewport_occluded", {from_depth ? nil : positions, normals, nil, from_depth ? depths : nil, nil, nil}, {image.uniform(settings)});
};

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Face-on and grazing planes stay unoccluded with stored or derived normals, from positions or depth", "[gpu]") {
    const auto slope = GENERATE(0.0F, 3.7320508F);
    const auto has_normals = GENERATE(false, true);
    const auto from_depth = GENERATE(false, true);
    CAPTURE(slope, has_normals, from_depth);
    constexpr NSUInteger side = 32;
    with_image(side, side, [=](const Image& image) {
        const float length = std::hypot(slope, 1.0F);
        const std::array normal{0.0F, -slope / length, 1.0F / length, 0.0F};
        const auto actual = occlusion(image, [slope](float, float y) { return slope * y; }, has_normals ? image.solid(normal, side, side) : nil, from_depth);
        image.each_pixel(actual, [&](NSUInteger x, NSUInteger y, const std::array<float, 4>& texel) {
            CAPTURE(x, y);
            CHECK(texel[0] >= 0.0F);
            CHECK(texel[0] <= 1e-3F);
            CHECK_THAT(std::span{texel}.last<3>(), Catch::Matchers::RangeEquals(std::span{normal}.first<3>(), test::Tolerance{.absolute = 1e-4}));
        });
    });
}

TEST_CASE("Inside corners darken toward a right-angle crease and clear beyond the occlusion radius", "[gpu]") {
    constexpr NSUInteger side = 32;
    with_image(side, side, [](const Image& image) static {
        const Surface surface{.image = image};
        const auto normals = surface.plane([](float x, float) static { return std::array{std::copysign(diagonal, -x), 0.0F, diagonal, 0.0F}; });
        const auto actual = occlusion(image, [](float x, float) static { return std::abs(x); }, normals);
        const auto segment = [](double cosine) static {
            const double bounded = std::min(cosine, 1.0);
            return (std::acos(bounded) - (bounded * std::sqrt(1 - (bounded * bounded)))) / std::numbers::pi;
        };
        std::ranges::for_each(std::views::iota(12 * side, 20 * side), [&](NSUInteger pixel) {
            const double distance = std::numbers::sqrt2 * static_cast<double>(std::abs(surface.x(pixel % side)));
            const auto shade = static_cast<double>(actual[pixel][0]);
            CAPTURE(pixel, distance);
            CHECK(shade >= segment(distance / 0.4) - 0.02);
            CHECK(shade <= (distance < 0.8 ? segment(distance / 0.8) + 0.02 : 1e-3));
        });
    });
}

TEST_CASE("Sun shadows cover the floor behind a raised block at maximum steps and samples", "[gpu]") {
    constexpr NSUInteger width = 32;
    constexpr NSUInteger height = 4;
    with_image(width, height, [](const Image& image) static {
        constexpr std::array color{0.25F, 0.5F, 0.75F, 1.0F};
        const Surface surface{.image = image};
        const viewport_shadow settings{
            .camera = {.camera = surface.camera(), .depth = {.scale = 1}, .jitter = {}},
            .contact = {.bias = 0.02F, .thickness = 0.45F, .growth = 1, .soft = {}, .clearance = 0, .fade = 0, .steps = 128},
            .sun = {.x = diagonal, .y = 0, .z = diagonal},
            .sun_cosine = 0.99998917F,
            .up = {.x = 0, .y = 0, .z = 1},
            .reach = 4,
            .lift = 0.02F,
            .strength = 1,
            .grazing = 0,
            .samples = 16,
            .seed = 0,
            .frame = 0
        };
        const auto positions = surface.positions([](float x, float) static { return x < 0 ? -10.0F : -9.0F; });
        const auto normals = image.solid({0, 0, 1, 0}, width, height);
        const auto actual = image.pass("viewport_shadowed", {positions, image.solid(color, width, height), normals, nil}, {image.uniform(settings)});
        const auto shades = image.pass("viewport_shadowed", {positions, nil, normals, nil}, {image.uniform(settings)});
        image.each_pixel(shades, [&](NSUInteger x, NSUInteger y, const auto& texel) {
            CAPTURE(x, y);
            CHECK_THAT(texel[0], Catch::Matchers::WithinAbs(1 - (actual[(y * width) + x][0] / color[0]), 1e-5));
        });
        image.each_pixel(actual, [&](NSUInteger x, NSUInteger y, const auto& texel) {
            const float distance = -surface.x(x);
            const bool shaded = distance > 0 && distance < 1;
            const bool penumbra = std::abs(distance - 0.8F) <= 0.2F;
            CAPTURE(x, y, distance);
            CHECK_THAT(texel[3], Catch::Matchers::WithinULP(color[3], 0));
            std::ranges::for_each(std::views::indices(3UZ), [&](std::size_t channel) {
                const auto lit = static_cast<double>(color[channel]);
                const auto expected = shaded ? 0.0 : lit;
                CAPTURE(channel);
                CHECK_THAT(texel[channel], Catch::Matchers::WithinAbs(penumbra ? lit / 2 : expected, (penumbra ? 0.5 : 0.02) * lit));
            });
        });
    });
}

TEST_CASE("A lit wall sends its color onto the floor beside it and none onto a floor out of reach", "[gpu]") {
    constexpr NSUInteger side = 32;
    with_image(side, side, [](const Image& image) static {
        const Surface surface{.image = image};
        const auto positions = surface.positions([](float x, float) static { return x < 0 ? -10 : (4 * x) - 10; });
        const float length = std::hypot(4.0F, 1.0F);
        const auto normals = surface.plane([&](float x, float) { return x < 0 ? std::array{0.0F, 0.0F, 1.0F, 0.0F} : std::array{-4 / length, 0.0F, 1 / length, 0.0F}; });
        const auto lighting = surface.plane([](float x, float) static { return x < 0 ? std::array{0.0F, 0.0F, 0.0F, 1.0F} : std::array{1.0F, 0.5F, 0.0F, 1.0F}; });
        const viewport_occlusion settings{
            .camera = {.camera = surface.camera(), .depth = {.scale = 1}, .jitter = {}}, .occlusion = {.radius = 0.8F, .thickness = 0.8F, .power = 1, .slices = 16, .steps = 32, .seed = 7, .frame = 0}
        };
        const auto written = [&] { return checked(image.gpu.texture(image.extent, MTLPixelFormatRGBA32Float, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite)); };
        const auto shares = written();
        const auto bounced = written();
        const auto light = image.read(bounced,
            std::array{Step{test::metal::Dispatch{
                .entry = "viewport_occluded",
                .grid = image.extent,
                .buffers = {{.index = 0, .buffer = image.uniform(settings)}},
                .textures = {
                    {.index = 0, .texture = shares},
                    {.index = 1, .texture = positions},
                    {.index = 2, .texture = normals},
                    {.index = 3, .texture = lighting},
                    {.index = 4, .texture = nil},
                    {.index = 5, .texture = nil},
                    {.index = 6, .texture = bounced}
                }
            }}});
        const auto beside = light[(side / 2 * side) + (side / 2) - 1];
        const auto beyond = light[(side / 2 * side) + 2];
        CHECK(beside[0] > 0.1F);
        CHECK_THAT(beside[1], Catch::Matchers::WithinAbs(0.5 * beside[0], 1e-4));
        CHECK_THAT(beyond[0], Catch::Matchers::WithinAbs(0, 1e-5));
    });
}

}
