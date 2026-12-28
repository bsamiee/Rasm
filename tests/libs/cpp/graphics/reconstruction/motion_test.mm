#import <Metal/MTLPixelFormat.h>
#import <Metal/MTLTexture.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <limits>
#include <ranges>
#include <span>
#include <vector>

#include "metal/image.hpp"

extern "C" {
#include "graphics/reconstruction/history.h"
}

namespace imaging {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr NSUInteger side = 8U;
constexpr float meters = 2.0F;

auto shifted(float across, float toward = 0.0F) -> metal_packed_float4x4 { return {.rows = {{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 1, 0}, {across, 0, toward, 1}}}; }

auto camera(float across) -> shading_camera_pose {
    return {.view_to_world = shifted(across), .lens = {.kind = shading_camera_projection_orthographic, .width = side, .height = side, .size = {8.0F, 8.0F}}};
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A frame's motion leads each pixel to where its object stood and drops history nothing leads to", "[gpu][reconstruction]") {
    const bool moves = GENERATE(false, true);
    CAPTURE(moves);
    with_image(side, side, [moves](const Image& image) {
        const auto writable = [&](MTLPixelFormat format) { return checked(image.gpu.texture(MTLSizeMake(side, side, 1), format, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite)); };
        const auto identifiers = std::views::indices(side * side)
                                 | std::views::transform([](NSUInteger at) static { return at % side < side / 2U ? 2U + static_cast<std::uint32_t>(at / side % 3U) : 7U; })
                                 | std::ranges::to<std::vector<std::uint32_t>>();
        const std::array objects{
            Object_motion{.previous_from_current = shifted(5), .first = 0, .count = 2}, Object_motion{.previous_from_current = shifted(1, -0.5F), .first = 2, .count = 3, .reactivity = 0.25F}
        };
        const Frame_motion record{
            .current = {.camera = camera(0), .depth = {.scale = 1, .empty = std::numeric_limits<float>::infinity()}, .jitter = {0, 0}},
            .previous = camera(-2),
            .objects = static_cast<std::uint32_t>(objects.size())
        };
        const auto motion = writable(MTLPixelFormatRGBA32Float);
        const auto reactive = writable(MTLPixelFormatRGBA32Float);
        const std::vector<Step> steps{test::metal::Dispatch{
            .entry = "frame_motion",
            .grid = MTLSizeMake(side, side, 1),
            .buffers = {{.index = 0, .buffer = image.uniform(record)}, {.index = 1, .buffer = checked(image.gpu.upload(objects))}},
            .textures =
                {{.index = 0, .texture = motion},
                    {.index = 1, .texture = image.solid({meters, 0, 0, 1}, side, side)},
                    {.index = 2, .texture = checked(image.gpu.texture(MTLSizeMake(side, side, 1), MTLPixelFormatR32Uint, MTLTextureUsageShaderRead, std::as_bytes(std::span{identifiers})))},
                    {.index = 3, .texture = reactive}},
            .constants = {{.index = frame_motion_constant_objects, .value = moves}}
        }};
        const auto led = image.read(motion, steps);
        const auto dropped = moves ? checked(image.gpu.read_texture<std::array<float, 4>>(reactive)) : std::vector<std::array<float, 4>>{};
        image.each_pixel(led, [&](NSUInteger x, NSUInteger y, const auto& texel) {
            const bool carried = moves && x < side / 2U;
            const auto pixels = carried ? 3.0F : 2.0F;
            CAPTURE(x, y);
            CHECK_THAT(texel[0], Catch::Matchers::WithinAbs(pixels, 1e-4));
            CHECK_THAT(texel[2], Catch::Matchers::WithinAbs(carried ? 0.75 : 1, 0));
            CHECK_THAT(texel[3], Catch::Matchers::WithinAbs(carried ? 0.5 : 0, 1e-4));
            const auto expected = static_cast<float>(x) + 0.5F + pixels >= static_cast<float>(side) ? 1.0F : carried ? 0.25F : 0.0F;
            CHECK((!moves || dropped[y * side + x][0] == expected));
        });
    });
}

TEST_CASE("A mirrored image moves by its own distance behind the glass", "[gpu][reconstruction]") {
    const bool mirrors = GENERATE(false, true);
    CAPTURE(mirrors);
    with_image(side, side, [mirrors](const Image& image) {
        const auto seen_from = [](float across) static {
            return shading_camera_pose{.view_to_world = shifted(across), .lens = {.kind = shading_camera_projection_rectilinear, .width = side, .height = side, .size = {2.0F, 2.0F}}};
        };
        const auto along = [](NSUInteger x, NSUInteger y) static {
            const auto tangent = [](NSUInteger at) static { return (static_cast<float>(at) + 0.5F - 4.0F) / 4.0F; };
            return std::array{meters * std::hypot(1.0F, tangent(x), tangent(y)), 0.0F, 0.0F, 0.0F};
        };
        const Frame_motion record{
            .current = {.camera = seen_from(0), .depth = {.scale = 1, .empty = std::numeric_limits<float>::infinity()}, .jitter = {0, 0}}, .previous = seen_from(-1), .objects = 0
        };
        const auto motion = checked(image.gpu.texture(MTLSizeMake(side, side, 1), MTLPixelFormatRGBA32Float, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite));
        std::vector<test::metal::Texture_binding> textures{
            {.index = 0, .texture = motion}, {.index = 1, .texture = image.solid({meters, 0, 0, 1}, side, side)}, {.index = 4, .texture = image.solid({0, 0, 1, 0}, side, side)}
        };
        textures.insert(textures.end(), mirrors ? 1UZ : 0UZ, {.index = 6, .texture = image.plane(side, side, along)});
        const std::vector<Step> steps{
            test::metal::Dispatch{.entry = "frame_motion", .grid = MTLSizeMake(side, side, 1), .buffers = {{.index = 0, .buffer = image.uniform(record)}}, .textures = textures}
        };
        image.each_pixel(image.read(motion, steps), [mirrors](NSUInteger x, NSUInteger y, const auto& texel) {
            CAPTURE(x, y);
            CHECK_THAT(texel[0], Catch::Matchers::WithinAbs(mirrors ? 1 : 2, 1e-3));
            CHECK_THAT(texel[3], Catch::Matchers::WithinAbs(0, 1e-4));
        });
    });
}

}
