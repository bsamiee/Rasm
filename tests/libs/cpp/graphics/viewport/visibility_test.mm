#import <Metal/MTLTexture.h>
#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <initializer_list>
#include <limits>
#include <numbers>
#include <ranges>
#include <span>

#include "graphics/imaging/depth/surface.hpp"
#include "metal/image.hpp"
#include "metal/operation.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/viewport/view.h"
#include "graphics/viewport/visibility.h"
}

namespace imaging {

namespace {

using test::metal::Operation_stage;
using test::metal::Supplied;

// --- [VALUES] --------------------------------------------------------------------------

constexpr float diagonal = std::numbers::sqrt2_v<float> / 2;
constexpr std::uint32_t side = 32U;

// --- [FIXTURES] ------------------------------------------------------------------------

struct Scene {
    const Image& image;
    Operation_stage stage{static_cast<std::uint32_t>(image.extent.width), static_cast<std::uint32_t>(image.extent.height)};

    auto surface() const -> Surface { return {.image = image}; }

    auto camera() const -> shading_camera_view { return {.camera = surface().camera(), .depth = {.scale = 1}, .jitter = {}}; }

    auto placed(auto height) const -> Supplied { return {.role = viewport_surface_role_positions, .object = surface().positions(height)}; }

    auto seen(auto height) const -> Supplied {
        return {.role = viewport_surface_role_depths, .object = surface().plane([&](float x, float y) { return std::array{-height(x, y), 0.0F, 0.0F, 1.0F}; })};
    }

    auto turned(auto normal) const -> Supplied { return {.role = viewport_surface_role_normals, .object = surface().plane(normal)}; }

    auto occlusion() const -> viewport_occlusion {
        return {
            .camera = camera(),
            .occlusion = {.radius = 0.8F, .thickness = 0.8F, .power = 1, .slices = 16, .steps = 32, .seed = 7, .frame = 0},
            .filter = {.smoothing = 0.2F, .normal_power = 8, .stride = 1}
        };
    }
};

auto upward(float, float) -> std::array<float, 4> { return {0, 0, 1, 0}; }

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Face-on and grazing planes stay unoccluded with stored or derived normals, from positions or depth", "[gpu]") {
    const auto slope = GENERATE(0.0F, 3.7320508F);
    const auto has_normals = GENERATE(false, true);
    const auto from_depth = GENERATE(false, true);
    CAPTURE(slope, has_normals, from_depth);
    with_image(side, side, [=](const Image& image) {
        const Scene scene{.image = image};
        const float length = std::hypot(slope, 1.0F);
        const std::array normal{0.0F, -slope / length, 1.0F / length, 0.0F};
        const auto height = [slope](float, float y) { return (slope * y) - 10; };
        const auto place = from_depth ? scene.seen(height) : scene.placed(height);
        const auto shares = [&](std::initializer_list<Supplied> supplied) { return scene.stage.picture(viewport_occlusion_plan, scene.occlusion(), viewport_occlusion_role_shares, supplied); };
        const auto actual = has_normals ? shares({place, scene.turned([&](float, float) { return normal; })}) : shares({place});
        image.each_pixel(actual, [&](NSUInteger x, NSUInteger y, const std::array<float, 4>& texel) {
            CAPTURE(x, y);
            CHECK(texel[0] >= 0.0F);
            CHECK(texel[0] <= 1e-3F);
            CHECK_THAT(std::span{texel}.last<3>(), Catch::Matchers::RangeEquals(std::span{normal}.first<3>(), test::Tolerance{.absolute = 1e-4}));
        });
    });
}

TEST_CASE("Inside corners darken toward a right-angle crease and clear beyond the occlusion radius", "[gpu]") {
    with_image(side, side, [](const Image& image) static {
        const Scene scene{.image = image};
        const auto actual = scene.stage.picture(viewport_occlusion_plan,
            scene.occlusion(),
            viewport_occlusion_role_shares,
            {scene.placed([](float x, float) static { return std::abs(x) - 10; }), scene.turned([](float x, float) static { return std::array{std::copysign(diagonal, -x), 0.0F, diagonal, 0.0F}; })});
        const auto segment = [](double cosine) static {
            const double bounded = std::min(cosine, 1.0);
            return (std::acos(bounded) - (bounded * std::sqrt(1 - (bounded * bounded)))) / std::numbers::pi;
        };
        std::ranges::for_each(std::views::iota(12U * side, 20U * side), [&](std::uint32_t pixel) {
            const double distance = std::numbers::sqrt2 * static_cast<double>(std::abs(scene.surface().x(pixel % side)));
            const auto shade = static_cast<double>(actual[pixel][0]);
            CAPTURE(pixel, distance);
            CHECK(shade >= segment(distance / 0.4) - 0.02);
            CHECK(shade <= (distance < 0.8 ? segment(distance / 0.8) + 0.02 : 1e-3));
        });
    });
}

TEST_CASE("Smoothing leaves an even shade as it is, ends at a step in depth, and darkens a scene by the share it writes without one", "[gpu]") {
    constexpr float left = 0.75F;
    constexpr float right = 0.25F;
    with_image(side, side, [](const Image& image) static {
        const Scene scene{.image = image};
        const Supplied place = scene.placed([](float x, float) static { return x < 0 ? -10.0F : -14.0F; });
        const Supplied shares{.role = viewport_occlusion_role_shares, .object = scene.surface().plane([](float x, float) static { return std::array{x < 0 ? left : right, 0.0F, 0.0F, 1.0F}; })};
        const Supplied lit{.role = viewport_occlusion_role_scene, .object = scene.surface().plane([](float, float) static { return std::array{1.0F, 0.5F, 0.25F, 1.0F}; })};
        const auto smooth = scene.stage.picture(viewport_occlusion_plan, scene.occlusion(), viewport_occlusion_role_picture, {place, shares});
        const auto darkened = scene.stage.picture(viewport_occlusion_plan, scene.occlusion(), viewport_occlusion_role_picture, {place, shares, lit});
        image.each_pixel(smooth, [&](NSUInteger x, NSUInteger y, const std::array<float, 4>& texel) {
            const float share = scene.surface().x(x) < 0 ? left : right;
            CAPTURE(x, y);
            CHECK_THAT(texel[0], Catch::Matchers::WithinAbs(share, 1e-3));
            CHECK_THAT(darkened[(y * side) + x][1], Catch::Matchers::WithinAbs(0.5 * (1 - texel[0]), 1e-3));
        });
    });
}

TEST_CASE("Sun shadows cover the floor behind a raised block at maximum steps and samples", "[gpu]") {
    constexpr NSUInteger width = 32;
    constexpr NSUInteger height = 4;
    with_image(width, height, [](const Image& image) static {
        static constexpr std::array color{0.25F, 0.5F, 0.75F, 1.0F};
        const Scene scene{.image = image};
        const viewport_shadow settings{
            .camera = scene.camera(),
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
        const Supplied place = scene.placed([](float x, float) static { return x < 0 ? -10.0F : -9.0F; });
        const Supplied normals = scene.turned(upward);
        const Supplied lit{.role = viewport_shadow_role_scene, .object = scene.surface().plane([](float, float) static { return color; })};
        const auto actual = scene.stage.picture(viewport_shadow_plan, settings, viewport_shadow_role_picture, {place, normals, lit});
        const auto shades = scene.stage.picture(viewport_shadow_plan, settings, viewport_shadow_role_picture, {place, normals});
        image.each_pixel(shades, [&](NSUInteger x, NSUInteger y, const auto& texel) {
            CAPTURE(x, y);
            CHECK_THAT(texel[0], Catch::Matchers::WithinAbs(1 - (actual[(y * width) + x][0] / color[0]), 1e-5));
        });
        image.each_pixel(actual, [&](NSUInteger x, NSUInteger y, const auto& texel) {
            const float distance = -scene.surface().x(x);
            const bool shaded = distance > 0 && distance < 1;
            const bool penumbra = std::abs(distance - 0.8F) <= 0.2F;
            CAPTURE(x, y, distance);
            CHECK_THAT(texel[3], Catch::Matchers::WithinULP(color[3], 0));
            std::ranges::for_each(std::views::indices(3UZ), [&](std::size_t channel) {
                const auto unshaded = static_cast<double>(color[channel]);
                const auto expected = shaded ? 0.0 : unshaded;
                CAPTURE(channel);
                CHECK_THAT(texel[channel], Catch::Matchers::WithinAbs(penumbra ? unshaded / 2 : expected, (penumbra ? 0.5 : 0.02) * unshaded));
            });
        });
    });
}

TEST_CASE("A lit wall sends its color onto the floor beside it and none onto a floor out of reach", "[gpu]") {
    with_image(side, side, [](const Image& image) static {
        const Scene scene{.image = image};
        const float length = std::hypot(4.0F, 1.0F);
        const Supplied place = scene.placed([](float x, float) static { return x < 0 ? -10 : (4 * x) - 10; });
        const Supplied normals = scene.turned([&](float x, float) { return x < 0 ? std::array{0.0F, 0.0F, 1.0F, 0.0F} : std::array{-4 / length, 0.0F, 1 / length, 0.0F}; });
        const Supplied lighting{.role = viewport_occlusion_role_light, .object = scene.surface().plane([](float x, float) static {
                                    return x < 0 ? std::array{0.0F, 0.0F, 0.0F, 1.0F} : std::array{1.0F, 0.5F, 0.0F, 1.0F};
                                })};
        const auto light = scene.stage.picture(viewport_occlusion_plan, scene.occlusion(), viewport_occlusion_role_bounced, {place, normals, lighting});
        const auto beside = light[(side / 2 * side) + (side / 2) - 1];
        const auto beyond = light[(side / 2 * side) + 2];
        CHECK(beside[0] > 0.1F);
        CHECK_THAT(beside[1], Catch::Matchers::WithinAbs(0.5 * beside[0], 1e-4));
        CHECK_THAT(beyond[0], Catch::Matchers::WithinAbs(0, 1e-5));
    });
}

TEST_CASE("A slanted mirror shows the block its rays meet, and its surroundings where they pass over it", "[gpu]") {
    const auto from_depth = GENERATE(false, true);
    CAPTURE(from_depth);
    with_image(side, side, [=](const Image& image) {
        constexpr float reflectance = 0.04F;
        constexpr float block = -9;
        const Scene scene{.image = image};
        const viewport_reflection settings{
            .camera = scene.camera(),
            .plane = {.origin = {}, .across = {.x = 1, .y = 0, .z = 0}, .up = {.x = 0, .y = 1, .z = 0}},
            .environment = {.x = 0, .y = 0, .z = 1, .w = 1},
            .reach = 10,
            .thickness = 2,
            .steps = 128,
            .reflectance = reflectance,
            .tolerance = std::numeric_limits<float>::infinity(),
            .lift = 0.001F,
            .roughness = 0,
            .edge_fade = 0,
            .alignment = 0,
            .distance_fade = 1
        };
        const auto height = [](float x, float) static { return x < -0.8F ? block : x < 0 ? -20.0F : x - 10; };
        const Supplied place = from_depth ? scene.seen(height) : scene.placed(height);
        const Supplied normals = scene.turned([](float x, float) static { return x < 0 ? std::array{0.0F, 0.0F, 1.0F, 0.0F} : std::array{-diagonal, 0.0F, diagonal, 0.0F}; });
        const Supplied lit{.role = viewport_reflection_role_scene, .object = scene.surface().plane([](float, float) static { return std::array{1.0F, 0.5F, 0.0F, 1.0F}; })};
        const auto mirrored = scene.stage.picture(viewport_reflection_plan, settings, viewport_reflection_role_picture, {place, normals, lit});
        const double share = reflectance + ((1 - reflectance) * std::pow(1 - static_cast<double>(diagonal), 5));
        image.each_pixel(mirrored, [&](NSUInteger x, NSUInteger y, const std::array<float, 4>& texel) {
            const float at = scene.surface().x(x);
            const bool met = at > 0.1F && at < 0.9F;
            const bool passed = at > 1.1F;
            CAPTURE(x, y, at);
            CHECK((!met || std::abs(texel[0] - share) < 1e-3));
            CHECK((!met || texel[2] == 0.0F));
            CHECK((!passed || std::abs(texel[2] - share) < 1e-3));
            CHECK((!passed || texel[0] == 0.0F));
        });
    });
}

}
