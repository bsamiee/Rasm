#import <Metal/MTLPixelFormat.h>
#import <Metal/MTLTexture.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>
#include <simd/vector_types.h>

#include <array>
#include <cmath>
#include <cstdint>
#include <limits>
#include <numbers>
#include <ranges>
#include <span>
#include <string>
#include <utility>
#include <vector>

#include "../image.hpp"
#include "catch2/tolerance.hpp"

extern "C" {
#include "graphics/effects/material.h"
}

namespace imaging {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Projection {
    const Image& image;
    id<MTLTexture> positions;
    id<MTLTexture> source;
    id<MTLTexture> charts;
    id<MTLTexture> properties = plane();
    id<MTLTexture> direction = plane();
    id<MTLTexture> features = plane();
    id<MTLTexture> coating = plane();
    id<MTLTexture> transmission = plane();

    Projection(const Image& target, id<MTLTexture> points, NSUInteger width, id<MTLTexture> base)
        : image{target}, positions{points}, source{base}, charts{labels(width)} {}

    Projection(const Image& target, id<MTLTexture> points)
        : Projection{target, points, target.extent.width, target.solid({0.0F, 0.0F, 0.0F, 1.0F}, target.extent.width, target.extent.height)} {}

    auto labels(NSUInteger chart_width) const -> id<MTLTexture> {
        const auto chart = [&](NSUInteger pixel) { return static_cast<std::uint32_t>(pixel % image.extent.width / chart_width); };
        const auto ids = std::views::indices(image.extent.width * image.extent.height) | std::views::transform(chart) | std::ranges::to<std::vector>();
        return checked(image.gpu.texture(image.extent, MTLPixelFormatR32Uint, MTLTextureUsageShaderRead, std::as_bytes(std::span{ids})));
    }

    auto plane() const -> id<MTLTexture> { return checked(image.gpu.texture(image.extent, MTLPixelFormatRGBA32Float, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite)); }

    auto bake(std::string kernel, const auto& pattern) const {
        return image.pass(std::move(kernel), {properties, direction, features, positions, charts, source, coating, transmission}, {image.uniform(pattern)});
    }

    auto read(id<MTLTexture> texture) const { return checked(image.gpu.read_texture<std::array<float, 4>>(texture)); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto finish(float scale) -> shader_surface_finish {
    shader_surface_finish surface{};
    surface.projection = simd_float4{0.0F, 0.0F, 0.0F, 1.0F};
    surface.projected_scale = scale;
    surface.opacity = 1.0F;
    surface.roughness = 0.25F;
    surface.metalness = 0.125F;
    surface.clear_coat = 1.0F;
    surface.coat_roughness = 0.5F;
    surface.dielectric_f0 = 0.0625F;
    return surface;
}

auto matches(const std::array<float, 4>& expected) { return Catch::Matchers::RangeEquals(std::array(expected), test::Tolerance{.absolute = 32.0 * double(std::numeric_limits<float>::epsilon())}); }

auto flakes(float scale) -> shader_metal_flake {
    shader_metal_flake flake{};
    flake.finish = finish(scale);
    flake.pitch = 1.0F;
    flake.density = 1.0F;
    flake.flake_radius = 0.25F;
    flake.flake_roughness = flake.finish.roughness;
    flake.embed_depth = 0.125F;
    flake.binder = simd_float4{0.0F, 0.0F, 0.0F, 1.0F};
    flake.dark = simd_float4{1.0F, 1.0F, 1.0F, 1.0F};
    return flake;
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Projected relief preserves world slopes at chart seams and leaves optical thickness in micrometers", "[gpu][procedural]") {
    const float scale = GENERATE(0.5F, 4.0F);
    with_image(6, 3, [&](const Image& image) {
        const auto positions = image.plane(6, 3, [](NSUInteger x, NSUInteger y) static { return std::array{static_cast<float>(x) / 8.0F, static_cast<float>(y) / 4.0F, 0.0F, 0.5F}; });
        const auto source = image.plane(6, 3, [](NSUInteger x, NSUInteger y) static {
            const float level = static_cast<float>(1U + x % 3U + 2U * y) / 8.0F;
            return std::array{level, level, level, 0.75F};
        });
        const Projection projection{image, positions, 3U, source};
        const shader_lit pattern{.finish = finish(scale), .base = {}, .relief = 0.25F, .sourced = 1U};
        const auto base = projection.bake("bake_lit", pattern);
        const auto properties = projection.read(projection.properties);
        const auto coating = projection.read(projection.coating);
        const auto normals = image.solid({0.0F, 0.0F, 1.0F, 1.0F}, 6, 3);
        const auto tangents = image.solid({1.0F, 0.0F, 0.0F, 1.0F}, 6, 3);
        const auto relief = image.pass("height_normals_projected", {projection.properties, positions, projection.charts, normals, tangents});
        auto optical = pattern.finish;
        optical.film = {.thickness = 0.5F, .refractive_index = 1.5F, .substrate_index = 1.25F, .strength = 0.875F};
        const shader_thin_film film{.finish = optical, .base = {}, .cosine = 1.0F, .variation = 0.25F, .sourced = 1U};
        const auto tint = projection.bake("bake_thin_film", film);
        const auto features = projection.read(projection.features);
        const float length = std::sqrt(scale * scale + 0.125F);
        image.each_pixel(relief, [&](NSUInteger x, NSUInteger y, const auto& normal) {
            CAPTURE(scale, x, y);
            const auto pixel = y * image.extent.width + x;
            const float gray = static_cast<float>(1U + x % 3U + 2U * y) / 8.0F;
            const float height = gray / (4.0F * scale);
            CHECK_THAT(base[pixel], matches({gray, gray, gray, 0.75F}));
            CHECK_THAT(tint[pixel], matches({gray, gray, gray, 0.75F}));
            CHECK_THAT(features[pixel], matches({0.5F + 0.25F * gray, 1.5F, 1.25F, 0.875F}));
            CHECK_THAT(properties[pixel], matches({height, 0.25F, 0.125F, 0.5F}));
            CHECK_THAT(coating[pixel], matches({1.0F, 0.5F, height, 0.0625F}));
            CHECK_THAT(normal, matches({-0.25F / length, -0.25F / length, scale / length, 0.5F}));
        });
    });
}

TEST_CASE("Parallel pixel axes integrate both widths at a metal flake and a cut concrete tie", "[gpu][procedural]") {
    with_image(2, 2, [](const Image& image) static {
        const auto positions = image.plane(2, 2, [](NSUInteger x, NSUInteger y) static { return std::array{static_cast<float>(10U + 2U * x + y) / 32.0F, 0.25F, 0.0F, 1.0F}; });
        const Projection projection{image, positions};
        const auto flake = flakes(2.0F);
        const auto base = projection.bake("bake_metal_flake", flake);
        const auto properties = projection.read(projection.properties);
        shader_concrete panel{};
        panel.finish = flake.finish;
        panel.base = simd_float4{0.25F, 0.5F, 1.0F, 0.5F};
        panel.recess = panel.base;
        panel.panel = simd_float2{1.0F, 1.0F};
        panel.ties = simd_float2{1.0F, 1.0F};
        panel.tie_radius = 0.3125F;
        panel.tie_seat_radius = 0.1875F;
        panel.tie_depth = 1.0F;
        panel.removal_depth = 0.5625F * (panel.tie_depth - 0.23F * panel.tie_seat_radius);
        const auto concrete = projection.bake("bake_concrete", panel);
        image.each_pixel(projection.read(projection.features), [&](NSUInteger x, NSUInteger y, const auto& masks) {
            CAPTURE(x, y);
            constexpr std::array coverage{1.0F, 0.5F, 15.0F / 16.0F, 1.0F / 16.0F};
            const auto pixel = y * image.extent.width + x;
            const float area = coverage[pixel];
            CHECK_THAT(base[pixel], matches({area, area, area, 1.0F}));
            CHECK_THAT(properties[pixel], matches({area / 16.0F, 0.25F, area, 1.0F}));
            CHECK_THAT(concrete[pixel], matches({0.25F, 0.5F, 1.0F, 0.5F}));
            CHECK_THAT(masks, matches({0.0F, 0.0F, area, 0.0F}));
        });
    });
}

TEST_CASE("Subpixel flake edges retain the circular segment across narrow and curved footprints", "[gpu][procedural]") {
    const float height = GENERATE(0x1p-16F, 0x1p-7F);
    with_image(2, 2, [&](const Image& image) {
        constexpr float width = 0x1p-10F;
        const auto positions =
            image.plane(2, 2, [&](NSUInteger x, NSUInteger y) { return std::array{(0.75F + width * static_cast<float>(x)) / 2.0F, (0.5F + height * static_cast<float>(y)) / 2.0F, 0.0F, 1.0F}; });
        const Projection projection{image, positions};
        const auto pigment = projection.bake("bake_metal_flake", flakes(2.0F));
        image.each_pixel(pigment, [&](NSUInteger x, NSUInteger y, const auto& texel) {
            CAPTURE(height, x, y);
            const auto sector = [](double ordinate) static { return 0.5 * (ordinate * std::sqrt(0.0625 - ordinate * ordinate) + 0.0625 * std::asin(4.0 * ordinate)); };
            const double lower = (static_cast<double>(y) - 0.5) * double(height);
            const double chord = (sector(lower + double(height)) - sector(lower)) / double(height);
            const double area = x == 0U ? 0.5 + (chord - 0.25) / double(width) : 0.0;
            CHECK_THAT(texel, Catch::Matchers::RangeEquals(std::array{area, area, area, 1.0}, test::Tolerance{.absolute = 2.0e-5}));
        });
    });
}

TEST_CASE("A pixel covering one quadrant of a flake or rounded ceramic corner retains a quarter disc", "[gpu][procedural]") {
    with_image(2, 2, [](const Image& image) static {
        const auto positions =
            image.plane(2, 2, [](NSUInteger x, NSUInteger y) static { return std::array{0.3125F - 0.125F * static_cast<float>(x), 0.3125F - 0.125F * static_cast<float>(y), 0.0F, 1.0F}; });
        const Projection projection{image, positions};
        const auto flake = flakes(2.0F);
        const auto pigment = projection.bake("bake_metal_flake", flake);
        shader_ceramic tile{};
        tile.finish = flake.finish;
        tile.tile = simd_float2{1.0F, 1.0F};
        tile.body = simd_float4{0.0F, 0.0F, 0.0F, 1.0F};
        tile.joint = 0.25F;
        tile.arris = 0.25F;
        const auto ceramic = projection.bake("bake_ceramic", tile);
        image.each_pixel(projection.read(projection.features), [&](NSUInteger x, NSUInteger y, const auto& masks) {
            CAPTURE(x, y);
            constexpr float area = std::numbers::pi_v<float> / 4.0F;
            const auto pixel = y * image.extent.width + x;
            CHECK_THAT(pigment[pixel], matches({area, area, area, 1.0F}));
            CHECK_THAT(ceramic[pixel], matches({0.0F, 0.0F, 0.0F, area}));
            CHECK_THAT(masks[0], Catch::Matchers::WithinAbs(std::numbers::pi / 4.0, 1.0e-6));
        });
    });
}

TEST_CASE("Concrete reveal coverage and integrated depth follow both walls of a tapered joint", "[gpu][procedural]") {
    const auto [depth, bottom] = GENERATE(table<float, float>({{0.0625F, 0.26F}, {-0.0625F, 0.14F}}));
    with_image(2, 2, [&](const Image& image) {
        const auto positions =
            image.plane(2, 2, [](NSUInteger x, NSUInteger y) static { return std::array{(static_cast<float>(4U * x + 2U * y) - 1.0F) / 64.0F, 1.0F + 0.5F * static_cast<float>(y), 0.0F, 1.0F}; });
        const Projection projection{image, positions};
        shader_concrete panel{};
        panel.finish = finish(2.0F);
        panel.base = simd_float4{1.0F, 1.0F, 1.0F, 1.0F};
        panel.recess = simd_float4{0.0F, 0.0F, 0.0F, 1.0F};
        panel.panel = simd_float2{2.0F, 8.0F};
        panel.joint_width = 0.03125F;
        panel.joint_depth = depth;
        const auto concrete = projection.bake("bake_concrete", panel);
        const auto properties = projection.read(projection.properties);
        const float area = (1.0F + bottom) / 2.0F;
        const float first = (1.0F + bottom + bottom * bottom) / 6.0F;
        const float near = (4.0F * area - first) / 8.0F;
        const std::array heights{near, first / 8.0F, near, 0.0F};
        image.each_pixel(projection.read(projection.features), [&](NSUInteger x, NSUInteger y, const auto& masks) {
            CAPTURE(depth, x, y);
            constexpr std::array coverage{0.4375F, 0.0625F, 0.4375F, 0.0F};
            const auto pixel = y * image.extent.width + x;
            const float shade = 1.0F - 0.34F * heights[pixel];
            CHECK_THAT(concrete[pixel], matches({shade, shade, shade, 1.0F}));
            CHECK_THAT(masks, matches({0.0F, 0.0F, 0.0F, coverage[pixel]}));
            CHECK_THAT(properties[pixel][0], Catch::Matchers::WithinAbs(-double(depth) * double(heights[pixel]) / 2.0, 1.0e-7));
        });
    });
}

TEST_CASE("Filtered masonry and ceramic rows retain joint area, mortar crown and conditional glaze thickness", "[gpu][procedural]") {
    const float scale = GENERATE(0.5F, 4.0F);
    with_image(2, 4, [&](const Image& image) {
        const auto positions =
            image.plane(2, 4, [&](NSUInteger x, NSUInteger y) { return std::array{4.0F * static_cast<float>(x) / scale, (0.125F + 0.25F * static_cast<float>(y)) / scale, 0.0F, 1.0F}; });
        const Projection projection{image, positions};
        shader_masonry brick{};
        brick.finish = finish(scale);
        brick.module = simd_float2{1.0F, 1.0F};
        brick.light = simd_float4{1.0F, 1.0F, 1.0F, 1.0F};
        brick.dark = brick.light;
        brick.mortar = simd_float4{0.0F, 0.0F, 0.0F, 1.0F};
        brick.mortar_width = 0.25F;
        brick.mortar_crown = 0.0625F;
        brick.depth = 0.25F;
        const auto masonry = projection.bake("bake_masonry_running", brick);
        const auto relief = projection.read(projection.properties);
        shader_ceramic tile{};
        tile.finish = brick.finish;
        tile.tile = brick.module;
        tile.glaze = brick.light;
        tile.mortar = brick.mortar;
        tile.joint = 0.5F * brick.mortar_width;
        tile.depth = brick.depth;
        tile.glaze_thickness = 0.0625F;
        tile.glaze_roughness = 0.25F;
        const auto enamel = projection.bake("bake_ceramic", tile);
        const auto properties = projection.read(projection.properties);
        const auto coating = projection.read(projection.coating);
        image.each_pixel(projection.read(projection.transmission), [&](NSUInteger x, NSUInteger y, const auto& transmission) {
            CAPTURE(scale, x, y);
            constexpr std::array rows{0.5F, 1.0F, 1.0F, 0.5F};
            const auto pixel = y * image.extent.width + x;
            const float face = 0.75F * rows[y];
            const float bed = (1.0F - rows[y]) * 8.0F / 15.0F;
            const float crown = bed + (1.0F - bed) * 2.0F / 15.0F;
            CHECK_THAT(masonry[pixel], matches({face, face, face, 1.0F}));
            CHECK_THAT(enamel[pixel], matches({face, face, face, 1.0F}));
            CHECK_THAT(relief[pixel][0], Catch::Matchers::WithinAbs((0.25 * double(face) + 0.0625 * double(crown)) / double(scale), 1.0e-6));
            CHECK_THAT(properties[pixel], matches({0.25F * face / scale, 0.0F, 0.125F, 1.0F}));
            CHECK_THAT(coating[pixel], matches({face, 0.25F, 0.3125F * face / scale, 0.0625F}));
            CHECK_THAT(transmission, matches({1.0F, 1.0F, 1.0F, 0.0625F / scale}));
        });
    });
}

}
