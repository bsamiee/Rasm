#import <Metal/MTLPixelFormat.h>
#import <Metal/MTLTexture.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <array>
#include <cmath>
#include <functional>
#include <numbers>
#include <string>
#include <utility>
#include <vector>

#include "graphics/imaging/depth/surface.hpp"
#include "metal/image.hpp"

extern "C" {
#include "graphics/viewport/exposure.h"
#include "graphics/viewport/terrain.h"
}

namespace imaging {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr NSUInteger side = 32U;

struct Ground {
    Image image;
    NSUInteger cells;
    float (*height)(float, float);

    auto cell() const -> float { return 3.2F / static_cast<float>(cells); }

    auto record() const -> viewport_terrain {
        return {
            .camera = {.camera = Surface{.image = image}.camera(), .depth = {.scale = 1}, .jitter = {}},
            .plane = {.origin = {.x = -1.6F, .y = 1.6F, .z = -10}, .across = {.x = 1, .y = 0, .z = 0}, .up = {.x = 0, .y = 1, .z = 0}},
            .cell = {cell(), cell()},
            .rise = 1,
            .steps = viewport_terrain_most_steps,
            .identity = {.object = 1, .material = 2, .cut = 0}
        };
    }

    auto heights() const -> id<MTLTexture> {
        return image.plane(cells, cells, [&](NSUInteger column, NSUInteger row) {
            return std::array{height(((static_cast<float>(column) + 0.5F) * cell()) - 1.6F, 1.6F - ((static_cast<float>(row) + 0.5F) * cell())), 0.0F, 0.0F, 1.0F};
        });
    }

    auto written(NSUInteger extent = side) const -> id<MTLTexture> {
        return checked(image.gpu.texture(MTLSizeMake(extent, extent, 1), MTLPixelFormatRGBA32Float, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite));
    }

    auto ceiling(id<MTLTexture> stored, id<MTLTexture> output) const -> Step {
        return test::metal::Dispatch{.entry = "viewport_terrain_ceiling", .grid = MTLSizeMake(cells, cells, 1), .textures = {{.index = 0, .texture = output}, {.index = 1, .texture = stored}}};
    }

    auto surfaces(std::string entry, id<MTLTexture> positions, id<MTLTexture> normals, id<MTLTexture> stored, id<MTLTexture> ceilings) const -> Step {
        const bool drawn = entry == "viewport_terrain_drawn";
        std::vector<test::metal::Texture_binding> textures{
            {.index = 0, .texture = positions}, {.index = 1, .texture = normals}, {.index = 2, .texture = stored}, {.index = 3, .texture = drawn ? ceilings : nil}
        };
        textures.insert(textures.end(), drawn ? 1U : 0U, {.index = 4, .texture = nil});
        return test::metal::Dispatch{.entry = std::move(entry), .grid = image.extent, .buffers = {{.index = 0, .buffer = image.uniform(record())}}, .textures = std::move(textures)};
    }
};

auto wave(float x, float y) -> float { return (0.3F * std::sin(2 * x)) + (0.2F * y); }

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Terrain drawn larger than its grid keeps the slope between two heights", "[gpu]") {
    const std::string entry = GENERATE("viewport_terrain_mapped", "viewport_terrain_drawn");
    CAPTURE(entry);
    with_image(side, side, [&](const Image& image) {
        const Ground ground{.image = image, .cells = 8, .height = [](float x, float y) static { return (0.5F * x) - (0.25F * y); }};
        const auto positions = ground.written();
        const auto normals = ground.written();
        const auto stored = ground.heights();
        const auto ceilings = ground.written(ground.cells);
        const std::array steps{ground.ceiling(stored, ceilings), ground.surfaces(entry, positions, normals, stored, ceilings)};
        const auto placed = image.read(positions, steps);
        const auto turned = image.read(normals, steps);
        const float length = std::hypot(0.5F, 0.25F, 1.0F);
        image.each_pixel(placed, [&](NSUInteger x, NSUInteger y, const std::array<float, 4>& texel) {
            const bool inside = x >= 8 && x < 24 && y >= 8 && y < 24;
            const auto& normal = turned[(y * side) + x];
            CAPTURE(x, y);
            CHECK(texel[3] == 1.0F);
            CHECK((!inside || std::abs(texel[2] - ((0.5F * texel[0]) - (0.25F * texel[1]) - 10)) < 1e-3F));
            CHECK((!inside || (std::abs(normal[0] + (0.5F / length)) < 1e-3F && std::abs(normal[1] - (0.25F / length)) < 1e-3F)));
        });
    });
}

TEST_CASE("A map passes through every height, and a missing one leaves a hole of its own size", "[gpu]") {
    with_image(side, side, [](const Image& image) static {
        const Ground ground{.image = image, .cells = side, .height = [](float x, float y) static { return x > 0.4F && x < 0.5F && y > 0.4F && y < 0.5F ? std::nanf("") : wave(x, y); }};
        const auto positions = ground.written();
        const auto stored = ground.heights();
        const auto placed = image.read(positions, std::array{ground.surfaces("viewport_terrain_mapped", positions, ground.written(), stored, nil)});
        image.each_pixel(placed, [&](NSUInteger x, NSUInteger y, const std::array<float, 4>& texel) {
            const float at = Surface{.image = image}.x(x);
            const float up = -Surface{.image = image}.x(y);
            const float height = ground.height(at, up);
            CAPTURE(x, y);
            CHECK((std::isnan(height) ? texel[3] == 0.0F : texel[3] == 1.0F && std::abs(texel[2] + 10 - height) < 1e-4F));
        });
    });
}

TEST_CASE("Seen straight down, terrain lies where its map puts it", "[gpu]") {
    with_image(side, side, [](const Image& image) static {
        const Ground ground{.image = image, .cells = 16, .height = wave};
        const auto stored = ground.heights();
        const auto ceilings = ground.written(ground.cells);
        const auto drawn = ground.written();
        const auto mapped = ground.written();
        const auto seen = image.read(drawn, std::array{ground.ceiling(stored, ceilings), ground.surfaces("viewport_terrain_drawn", drawn, ground.written(), stored, ceilings)});
        const auto plan = image.read(mapped, std::array{ground.surfaces("viewport_terrain_mapped", mapped, ground.written(), stored, nil)});
        image.each_pixel(seen, [&](NSUInteger x, NSUInteger y, const std::array<float, 4>& texel) {
            const auto& expected = plan[(y * side) + x];
            CAPTURE(x, y);
            CHECK_THAT(texel[0], Catch::Matchers::WithinAbs(expected[0], 1e-4));
            CHECK_THAT(texel[2], Catch::Matchers::WithinAbs(expected[2], 1e-3));
        });
    });
}

TEST_CASE("A ridge shades the ground behind it as far as its height reaches at half a right angle, and hours add up over passes", "[gpu]") {
    with_image(side, side, [](const Image& image) static {
        constexpr float diagonal = std::numbers::sqrt2_v<float> / 2;
        const Ground ground{.image = image, .cells = side, .height = [](float x, float) static { return x > 0 && x < 0.3F ? 0.8F : 0.0F; }};
        const auto stored = ground.heights();
        const auto ceilings = ground.written(ground.cells);
        const auto positions = ground.written();
        const auto normals = image.solid({0, 0, 1, 0}, side, side);
        const viewport_exposure settings{
            .camera = ground.record().camera,
            .up = {.x = 0, .y = 0, .z = 1},
            .reading = viewport_exposure_reading_received,
            .suns = 1,
            .rim = 1,
            .falloff = 0,
            .rays = 1,
            .contrast = 0,
            .lift = 0.001F,
            .reach = 100,
            .mask = 0,
            .sequence = 0
        };
        const viewport_sun sun{.direction = {.x = diagonal, .y = 0, .z = diagonal}, .light = 1.5F};
        const auto exposed = [&](id<MTLTexture> number, id<MTLTexture> total, id<MTLTexture> before) -> Step {
            return test::metal::Dispatch{
                .entry = "viewport_terrain_exposed",
                .grid = image.extent,
                .buffers = {{.index = 0, .buffer = image.uniform(settings)}, {.index = 1, .buffer = image.uniform(ground.record())}, {.index = 2, .buffer = image.uniform(sun)}},
                .textures = {
                    {.index = 0, .texture = number},
                    {.index = 1, .texture = total},
                    {.index = 2, .texture = positions},
                    {.index = 3, .texture = normals},
                    {.index = 4, .texture = stored},
                    {.index = 5, .texture = ceilings},
                    {.index = 6, .texture = before}
                }
            };
        };
        const auto first = ground.written();
        const auto second = ground.written();
        const auto number = ground.written();
        const auto hours = image.read(number,
            std::array{
                ground.ceiling(stored, ceilings),
                ground.surfaces("viewport_terrain_mapped", positions, ground.written(), stored, nil),
                exposed(ground.written(), first, nil),
                exposed(number, second, first)
            });
        image.each_pixel(hours, [&](NSUInteger x, NSUInteger y, const std::array<float, 4>& texel) {
            const float at = Surface{.image = image}.x(x);
            const bool shaded = at < -0.15F && at > -0.6F;
            const bool lit = at < -1.0F || at > 0.5F;
            CAPTURE(x, y, at);
            CHECK((!shaded || texel[0] == 0.0F));
            CHECK((!lit || std::abs(texel[0] - 3) < 1e-5F));
        });
    });
}

}
