#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <array>
#include <cstdint>
#include <vector>

#include "catch2/tolerance.hpp"
#include "metal/image.hpp"
#include "surface.hpp"

extern "C" {
#include "graphics/imaging/finish/reprojection.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Relighting sums the first and last lights and reads an isolated interior light in a full table", "[gpu][finish]") {
    constexpr std::uint32_t side = 8;
    with_image(side, side, [](const Image& image) static {
        constexpr std::array prior{0.2F, 0.2F, 0.2F, 1.0F};
        const auto source = image.solid(prior, side, side);
        const auto depth = image.solid({10, 10, 10, 1}, side, side);
        const auto normals = image.solid({0, 0, 1, 0}, side, side);
        const auto albedo = image.solid({0.5F, 0.5F, 0.5F, 1}, side, side);
        const auto origin = image.uniform(metal_grid_origin{});
        const auto relit = [&](NSUInteger lights, auto weight) {
            const auto table = image.plane(3, lights, [&](NSUInteger attribute, NSUInteger light) {
                const float share = weight(light);
                const std::array<std::array<float, 4>, 3> attributes{{{0.3F, 0.2F, 1.0F, 0.0F}, {0.8F * share, 0.6F * share, 0.4F * share, 0.0F}, {}}};
                return attributes[attribute];
            });
            const Depth_relight record{
                .camera = Surface{.image = image}.camera(),
                .discontinuity = 0.5F,
                .shadow_bias = 0.01F,
                .roughness = 0.5F,
                .prior_illumination = 1,
                .lights = static_cast<std::uint32_t>(table.height),
                .has_normals = 1,
                .has_albedo = 1,
                .reserved = 0
            };
            return image.pass("depth_relight", {source, depth, normals, albedo, table}, {image.uniform(record), origin});
        };
        const auto single = relit(1, [](NSUInteger) static { return 1.0F; });
        CHECK(relit(Image::table_width, [](NSUInteger row) static { return row == 0 || row + 1 == Image::table_width ? 0.5F : 0.0F; }) == single);
        CHECK(relit(Image::table_width, [](NSUInteger row) static { return row == Image::table_width / 2 ? 1.0F : 0.0F; }) == single);
        image.each_pixel(single, [&](NSUInteger x, NSUInteger y, const auto& texel) {
            CAPTURE(x, y);
            CHECK(texel[0] > prior[0]);
            CHECK(texel[1] > prior[1]);
            CHECK(texel[2] > prior[2]);
            CHECK_THAT(texel[3], Catch::Matchers::WithinULP(prior[3], 0));
        });
    });
}

TEST_CASE("Motion maximum keeps velocity, depth and weight from the fastest texel in a 64 by 64 tile", "[gpu][finish]") {
    const auto [column, row] = GENERATE(table<std::uint32_t, std::uint32_t>({{0, 0}, {41, 23}, {63, 63}}));
    CAPTURE(column, row);
    with_image(1, 1, [column, row](const Image& image) {
        constexpr std::uint32_t side = 64;
        const auto velocity = image.plane(side, side, [=](NSUInteger x, NSUInteger y) { return x == column && y == row ? std::array{3.0F, -4.0F, 0.75F, 0.0F} : std::array{4.5F, 0.25F, 1.0F, 0.0F}; });
        const auto depth = image.plane(side, side, [](NSUInteger x, NSUInteger y) static { return std::array{static_cast<float>(1 + x + (side * y)), 0.0F, 0.0F, 1.0F}; });
        constexpr Camera_blur blur{.discontinuity = 0.5F, .shutter = 1, .reach = 64, .taps = 32, .tile = side};
        const auto actual = image.pass("camera_motion_maximum", {velocity, depth}, {image.uniform(blur), image.uniform(metal_grid_origin{})});
        CHECK(actual.front() == std::array{3.0F, -4.0F, static_cast<float>(1 + column + (side * row)), 0.75F});
    });
}

TEST_CASE("Motion blur preserves constant color at the largest tap count", "[gpu][finish]") {
    constexpr std::uint32_t side = 64;
    with_image(side, side, [](const Image& image) static {
        constexpr std::array color{0.25F, 0.5F, 0.75F, 1.0F};
        constexpr Camera_blur blur{.discontinuity = 0.5F, .shutter = 1, .reach = 200, .taps = 255, .tile = side};
        const auto velocity = image.solid({120, 50, 1, 0}, side, side);
        const auto depth = image.solid({5, 5, 5, 1}, side, side);
        const MTLSize grid = MTLSizeMake(1U + (image.extent.width - 1U) / blur.tile, 1U + (image.extent.height - 1U) / blur.tile, 1U);
        const auto maximum = checked(image.gpu.texture(grid, MTLPixelFormatRGBA32Float, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite));
        const std::vector<test::metal::Buffer_binding> buffers{{.index = 0, .buffer = image.uniform(blur)}, {.index = 1, .buffer = image.uniform(metal_grid_origin{})}};
        const auto actual = image.pass(
            {.entry = "camera_motion_blur",
                .buffers = buffers,
                .textures = {{.index = 1, .texture = image.solid(color, side, side)}, {.index = 2, .texture = velocity}, {.index = 3, .texture = maximum}, {.index = 4, .texture = depth}}},
            {test::metal::Dispatch{
                .entry = "camera_motion_maximum", .grid = grid, .buffers = buffers, .textures = {{.index = 0, .texture = maximum}, {.index = 1, .texture = velocity}, {.index = 2, .texture = depth}}
            }});
        image.each_pixel(actual, [&](NSUInteger x, NSUInteger y, const auto& texel) {
            CAPTURE(x, y);
            CHECK_THAT(texel, Catch::Matchers::RangeEquals(color, test::Tolerance{.absolute = 1e-5}));
        });
    });
}

}
