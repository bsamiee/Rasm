#import <Metal/MTLPixelFormat.h>
#import <Metal/MTLTexture.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>
#include <simd/vector_types.h>

#include <array>
#include <cmath>
#include <concepts>
#include <cstdint>
#include <functional>
#include <limits>
#include <numbers>
#include <ranges>
#include <span>
#include <string>
#include <tuple>
#include <utility>
#include <vector>

#include "catch2/tolerance.hpp"
#include "metal/image.hpp"

extern "C" {
#include "graphics/effects/material.h"
}

namespace effects {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto matches(const std::array<float, 4>& expected) { return Catch::Matchers::RangeEquals(auto(expected), test::Tolerance{.absolute = 32.0 * double(std::numeric_limits<float>::epsilon())}); }

// --- [FIXTURES] ------------------------------------------------------------------------

struct Projection {
    imaging::Image image;
    id<MTLTexture> positions;
    id<MTLTexture> source;
    id<MTLTexture> charts;
    id<MTLTexture> properties = plane();
    id<MTLTexture> direction = plane();
    id<MTLTexture> features = plane();
    id<MTLTexture> coating = plane();
    id<MTLTexture> transmission = plane();

    Projection(const imaging::Image& target, std::regular_invocable<NSUInteger, NSUInteger> auto sample, NSUInteger width, id<MTLTexture> base)
        : image{target}, positions{target.plane(target.extent.width, target.extent.height, std::move(sample))}, source{base}, charts{labels(width)} {}

    Projection(const imaging::Image& target, std::regular_invocable<NSUInteger, NSUInteger> auto sample)
        : Projection{target, std::move(sample), target.extent.width, target.solid({0.0F, 0.0F, 0.0F, 1.0F}, target.extent.width, target.extent.height)} {}

    template <auto... Planes>
    auto bake(std::string kernel, const auto& pattern) const {
        return std::array{
            image.pass(std::move(kernel), {properties, direction, features, positions, charts, source, coating, transmission}, {image.uniform(pattern)}),
            test::metal::checked(image.gpu.read_texture<std::array<float, 4>>(this->*Planes))...
        };
    }

    auto each_pixel(const auto& planes, auto visit) const -> void {
        image.each_pixel(std::get<0>(planes), [&](NSUInteger x, NSUInteger y, const auto&) {
            const auto index = y * image.extent.width + x;
            const auto pixel = std::apply([index](const auto&... plane) { return std::tie(plane[index]...); }, planes);
            std::invoke(visit, x, y, pixel);
        });
    }

private:
    auto labels(NSUInteger chart_width) const -> id<MTLTexture> {
        const auto chart = [&](NSUInteger pixel) { return static_cast<std::uint32_t>(pixel % image.extent.width / chart_width); };
        const auto ids = std::views::indices(image.extent.width * image.extent.height) | std::views::transform(chart) | std::ranges::to<std::vector>();
        return test::metal::checked(image.gpu.texture(image.extent, MTLPixelFormatR32Uint, MTLTextureUsageShaderRead, std::as_bytes(std::span{ids})));
    }

    auto plane() const -> id<MTLTexture> { return test::metal::checked(image.gpu.texture(image.extent, MTLPixelFormatRGBA32Float, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite)); }
};

auto finish(float scale) noexcept -> shader_surface_finish {
    shader_surface_finish made{};
    made.surface.base = simd_float4{1.0F, 1.0F, 1.0F, 1.0F};
    made.surface.conductor = simd_float4{1.0F, 1.0F, 1.0F, 0.125F};
    made.surface.opacity = 1.0F;
    made.surface.roughness = 0.25F;
    made.surface.coat = simd_float4{1.0F, 1.0F, 1.0F, 1.0F};
    made.surface.coat_roughness = 0.5F;
    made.surface.coat_ior = 1.5F;
    made.projected_scale = scale;
    made.projection = simd_float4{0.0F, 0.0F, 0.0F, 1.0F};
    return made;
}

auto flakes(float scale) noexcept -> shader_metal_flake {
    shader_metal_flake flake{};
    flake.finish = finish(scale);
    flake.binder = simd_float4{0.0F, 0.0F, 0.0F, 1.0F};
    flake.dark = simd_float4{1.0F, 1.0F, 1.0F, 1.0F};
    flake.pitch = 1.0F;
    flake.density = 1.0F;
    flake.flake_radius = 0.25F;
    flake.flake_roughness = flake.finish.surface.roughness;
    flake.embed_depth = 0.125F;
    return flake;
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Projected relief preserves world slopes at chart seams and leaves optical thickness in micrometers", "[gpu][materials]") {
    const float scale = GENERATE(0.5F, 4.0F);
    imaging::with_image(6, 3, [scale](const imaging::Image& image) {
        constexpr NSUInteger chart_width = 3U;
        const auto position = [](NSUInteger x, NSUInteger y) static { return std::array{static_cast<float>(x) / 8.0F, static_cast<float>(y) / 4.0F, 0.0F, 0.5F}; };
        const auto signal = [](NSUInteger x, NSUInteger y) static { return static_cast<float>(1U + x % chart_width + 2U * y) / 8.0F; };
        const auto source = image.plane(image.extent.width, image.extent.height, [&](NSUInteger x, NSUInteger y) {
            const float level = signal(x, y);
            return std::array{level, level, level, 0.75F};
        });
        const Projection projection{image, position, chart_width, source};
        const shader_lit pattern{.finish = finish(scale), .base = {}, .relief = 0.25F, .sourced = 1U};
        const auto [base, properties, coating] = projection.bake<&Projection::properties, &Projection::coating>("bake_lit", pattern);
        const auto normals = image.solid({0.0F, 0.0F, 1.0F, 1.0F}, image.extent.width, image.extent.height);
        const auto tangents = image.solid({1.0F, 0.0F, 0.0F, 1.0F}, image.extent.width, image.extent.height);
        const auto relief = image.pass("height_normals_projected", {projection.properties, projection.positions, projection.charts, normals, tangents});
        auto optical = finish(scale);
        optical.surface.film_thickness = 0.5F;
        optical.surface.film_ior = 1.5F;
        optical.surface.ior = 1.25F;
        optical.surface.film_weight = 0.875F;
        const shader_thin_film film{.finish = optical, .base = {}, .cosine = 1.0F, .variation = 0.25F, .sourced = 1U};
        const auto [tint, features] = projection.bake<&Projection::features>("bake_thin_film", film);
        const float length = std::sqrt(scale * scale + 0.125F);
        projection.each_pixel(std::tie(relief, base, tint, features, properties, coating), [&](NSUInteger x, NSUInteger y, const auto& pixel) {
            const auto& [normal, pigment, film_tint, interference, material, coat] = pixel;
            CAPTURE(scale, x, y);
            const float gray = signal(x, y);
            const float height = gray / (4.0F * scale);
            CHECK_THAT(pigment, matches({gray, gray, gray, 0.75F}));
            CHECK_THAT(film_tint, matches({gray, gray, gray, 0.75F}));
            CHECK_THAT(interference, matches({0.5F + 0.25F * gray, 1.5F, 1.25F, 0.875F}));
            CHECK_THAT(material, matches({height, 0.25F, 0.125F, 0.5F}));
            CHECK_THAT(coat, matches({1.0F, 0.5F, height, 1.5F}));
            CHECK_THAT(normal, matches({-0.25F / length, -0.25F / length, scale / length, 0.5F}));
        });
    });
}

TEST_CASE("Parallel pixel axes integrate both widths at a metal flake and a cut concrete tie", "[gpu][materials]") {
    imaging::with_image(2, 2, [](const imaging::Image& image) static {
        const Projection projection{image, [](NSUInteger x, NSUInteger y) static { return std::array{static_cast<float>(10U + 2U * x + y) / 32.0F, 0.25F, 0.0F, 1.0F}; }};
        const auto flake = flakes(2.0F);
        const auto [base, properties] = projection.bake<&Projection::properties>("bake_metal_flake", flake);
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
        const auto [concrete, features] = projection.bake<&Projection::features>("bake_concrete", panel);
        constexpr std::array coverage{std::array{1.0F, 0.5F}, std::array{15.0F / 16.0F, 1.0F / 16.0F}};
        projection.each_pixel(std::tie(features, base, properties, concrete), [&coverage](NSUInteger x, NSUInteger y, const auto& pixel) {
            const auto& [masks, pigment, material, cement] = pixel;
            CAPTURE(x, y);
            const float area = coverage[y][x];
            CHECK_THAT(pigment, matches({area, area, area, 1.0F}));
            CHECK_THAT(material, matches({area / 16.0F, 0.25F, area, 1.0F}));
            CHECK_THAT(cement, matches({0.25F, 0.5F, 1.0F, 0.5F}));
            CHECK_THAT(masks, matches({0.0F, 0.0F, area, 0.0F}));
        });
    });
}

TEST_CASE("Subpixel flake edges retain the circular segment across narrow and curved footprints", "[gpu][materials]") {
    const float height = GENERATE(0x1p-16F, 0x1p-7F);
    imaging::with_image(2, 2, [height](const imaging::Image& image) {
        constexpr float width = 0x1p-10F;
        const Projection projection{image, [height](NSUInteger x, NSUInteger y) {
                                        return std::array{(0.75F + width * static_cast<float>(x)) / 2.0F, (0.5F + height * static_cast<float>(y)) / 2.0F, 0.0F, 1.0F};
                                    }};
        const auto [pigment] = projection.bake("bake_metal_flake", flakes(2.0F));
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

TEST_CASE("A pixel covering one quadrant of a flake or rounded ceramic corner retains a quarter disc", "[gpu][materials]") {
    imaging::with_image(2, 2, [](const imaging::Image& image) static {
        const Projection projection{image, [](NSUInteger x, NSUInteger y) static {
                                        return std::array{0.3125F - 0.125F * static_cast<float>(x), 0.3125F - 0.125F * static_cast<float>(y), 0.0F, 1.0F};
                                    }};
        const auto flake = flakes(2.0F);
        const auto [pigment] = projection.bake("bake_metal_flake", flake);
        shader_ceramic tile{};
        tile.finish = flake.finish;
        tile.tile = simd_float2{1.0F, 1.0F};
        tile.body = simd_float4{0.0F, 0.0F, 0.0F, 1.0F};
        tile.joint = 0.25F;
        tile.arris = 0.25F;
        const auto [ceramic, features] = projection.bake<&Projection::features>("bake_ceramic", tile);
        projection.each_pixel(std::tie(features, pigment, ceramic), [](NSUInteger x, NSUInteger y, const auto& pixel) static {
            const auto& [masks, flake_pixel, tile_pixel] = pixel;
            CAPTURE(x, y);
            constexpr float area = std::numbers::pi_v<float> / 4.0F;
            CHECK_THAT(flake_pixel, matches({area, area, area, 1.0F}));
            CHECK_THAT(tile_pixel, matches({0.0F, 0.0F, 0.0F, area}));
            CHECK_THAT(masks[0], Catch::Matchers::WithinAbs(std::numbers::pi / 4.0, 1.0e-6));
        });
    });
}

TEST_CASE("Concrete reveal coverage and integrated depth follow both walls of a tapered joint", "[gpu][materials]") {
    const auto [depth, bottom] = GENERATE(table<float, float>({{0.0625F, 0.26F}, {-0.0625F, 0.14F}}));
    imaging::with_image(2, 2, [depth, bottom](const imaging::Image& image) {
        const Projection projection{image, [](NSUInteger x, NSUInteger y) static {
                                        return std::array{(static_cast<float>(4U * x + 2U * y) - 1.0F) / 64.0F, 1.0F + 0.5F * static_cast<float>(y), 0.0F, 1.0F};
                                    }};
        shader_concrete panel{};
        panel.finish = finish(2.0F);
        panel.base = simd_float4{1.0F, 1.0F, 1.0F, 1.0F};
        panel.recess = simd_float4{0.0F, 0.0F, 0.0F, 1.0F};
        panel.panel = simd_float2{2.0F, 8.0F};
        panel.joint_width = 0.03125F;
        panel.joint_depth = depth;
        const auto [concrete, properties, features] = projection.bake<&Projection::properties, &Projection::features>("bake_concrete", panel);
        const float area = (1.0F + bottom) / 2.0F;
        const float first = (1.0F + bottom + bottom * bottom) / 6.0F;
        const float near = (4.0F * area - first) / 8.0F;
        const std::array heights{std::array{near, first / 8.0F}, std::array{near, 0.0F}};
        projection.each_pixel(std::tie(features, concrete, properties), [depth, &heights](NSUInteger x, NSUInteger y, const auto& pixel) {
            const auto& [masks, color, material] = pixel;
            CAPTURE(depth, x, y);
            constexpr std::array coverage{std::array{0.4375F, 0.0625F}, std::array{0.4375F, 0.0F}};
            const float height = heights[y][x];
            const float shade = 1.0F - 0.34F * height;
            CHECK_THAT(color, matches({shade, shade, shade, 1.0F}));
            CHECK_THAT(masks, matches({0.0F, 0.0F, 0.0F, coverage[y][x]}));
            CHECK_THAT(material[0], Catch::Matchers::WithinAbs(-double(depth) * double(height) / 2.0, 1.0e-7));
        });
    });
}

TEST_CASE("Filtered masonry and ceramic rows retain joint area, mortar crown and conditional glaze thickness", "[gpu][materials]") {
    const float scale = GENERATE(0.5F, 4.0F);
    imaging::with_image(2, 4, [scale](const imaging::Image& image) {
        const Projection projection{image, [scale](NSUInteger x, NSUInteger y) {
                                        return std::array{4.0F * static_cast<float>(x) / scale, (0.125F + 0.25F * static_cast<float>(y)) / scale, 0.0F, 1.0F};
                                    }};
        shader_masonry brick{};
        brick.finish = finish(scale);
        brick.module = simd_float2{1.0F, 1.0F};
        brick.light = simd_float4{1.0F, 1.0F, 1.0F, 1.0F};
        brick.dark = brick.light;
        brick.mortar = simd_float4{0.0F, 0.0F, 0.0F, 1.0F};
        brick.mortar_width = 0.25F;
        brick.mortar_crown = 0.0625F;
        brick.depth = 0.25F;
        const auto [masonry, relief] = projection.bake<&Projection::properties>("bake_masonry_running", brick);
        shader_ceramic tile{};
        tile.finish = brick.finish;
        tile.tile = brick.module;
        tile.glaze = brick.light;
        tile.mortar = brick.mortar;
        tile.joint = 0.5F * brick.mortar_width;
        tile.depth = brick.depth;
        tile.glaze_thickness = 0.0625F;
        tile.glaze_roughness = 0.25F;
        const auto [enamel, properties, coating, transmitted] = projection.bake<&Projection::properties, &Projection::coating, &Projection::transmission>("bake_ceramic", tile);
        projection.each_pixel(std::tie(transmitted, masonry, enamel, relief, properties, coating), [scale](NSUInteger x, NSUInteger y, const auto& pixel) {
            const auto& [transmission, brick_pixel, tile_pixel, height, material, coat] = pixel;
            CAPTURE(scale, x, y);
            constexpr std::array rows{0.5F, 1.0F, 1.0F, 0.5F};
            const float face = 0.75F * rows[y];
            const float bed = (1.0F - rows[y]) * 8.0F / 15.0F;
            const float crown = bed + (1.0F - bed) * 2.0F / 15.0F;
            CHECK_THAT(brick_pixel, matches({face, face, face, 1.0F}));
            CHECK_THAT(tile_pixel, matches({face, face, face, 1.0F}));
            CHECK_THAT(height[0], Catch::Matchers::WithinAbs((0.25 * double(face) + 0.0625 * double(crown)) / double(scale), 1.0e-6));
            CHECK_THAT(material, matches({0.25F * face / scale, 0.0F, 0.125F, 1.0F}));
            CHECK_THAT(coat, matches({face, 0.25F, 0.3125F * face / scale, 1.5F}));
            CHECK_THAT(transmission, matches({1.0F, 1.0F, 1.0F, 0.0625F / scale}));
        });
    });
}

}
