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
#include <vector>

#include "metal/operation.hxx"
#include "scene.hxx"
#include "testing/tolerance.hxx"

extern "C" {
#include "graphics/viewport/plans.h"
#include "graphics/viewport/view.h"
#include "graphics/viewport/visibility.h"
}

namespace graphics::viewport {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

using test::metal::Supplied;

constexpr float diagonal = std::numbers::sqrt2_v<float> / 2;

auto occluded(const Scene& scene, std::initializer_list<Supplied> supplied) -> std::vector<std::array<float, 4>> {
    const viewport_occlusion occlusion{
        .camera = scene.camera(),
        .occlusion = {.radius = 0.8F, .thickness = 0.8F, .power = 1, .slices = 16, .steps = 32, .seed = 7, .frame = 0},
        .filter = {.smoothing = 0.2F, .normal_power = 8, .stride = 1, .pixel = 1}
    };
    return scene.stage.picture(viewport_occlusion_plan, occlusion, viewport_occlusion_role_shares, supplied);
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Face-on and grazing planes stay unoccluded with stored or derived normals, from positions or depth", "[gpu]") {
    const auto slope = GENERATE(0.0F, 3.7320508F);
    const auto stored = GENERATE(false, true);
    const auto from_depth = GENERATE(false, true);
    CAPTURE(slope, stored, from_depth);
    const Scene scene;
    const float length = std::hypot(slope, 1.0F);
    const std::array normal{0.0F, -slope / length, 1.0F / length, 0.0F};
    const auto place = from_depth ? scene.plane(viewport_surface_role_depths, [slope](float, float y) { return std::array{10 - (slope * y), 0.0F, 0.0F, 1.0F}; })
                                  : scene.placed([slope](float, float y) { return (slope * y) - 10; });
    const auto facing = scene.even(viewport_surface_role_normals, normal);
    const auto shares = stored ? occluded(scene, {place, facing}) : occluded(scene, {place});
    scene.each_pixel(shares, [&](std::uint32_t x, std::uint32_t y, const std::array<float, 4>& texel) {
        CAPTURE(x, y);
        CHECK(texel[0] >= 0.0F);
        CHECK(texel[0] <= 1e-3F);
        CHECK_THAT(std::span{texel}.last<3>(), Catch::Matchers::RangeEquals(std::span{normal}.first<3>(), test::Tolerance{.absolute = 1e-4}));
    });
}

TEST_CASE("Inside corners darken toward a right-angle crease and clear beyond the occlusion radius", "[gpu]") {
    const Scene scene;
    const auto fold = scene.placed([](float x, float) static { return std::abs(x) - 10; });
    const auto normals = scene.plane(viewport_surface_role_normals, [](float x, float) static { return std::array{std::copysign(diagonal, -x), 0.0F, diagonal, 0.0F}; });
    const auto segment = [](double cosine) static {
        const double bounded = std::min(cosine, 1.0);
        return (std::acos(bounded) - (bounded * std::sqrt(1 - (bounded * bounded)))) / std::numbers::pi;
    };
    scene.each_pixel(occluded(scene, {fold, normals}), [&](std::uint32_t x, std::uint32_t y, const std::array<float, 4>& texel) {
        const bool inside = y >= 12U && y < 20U;
        const double distance = std::numbers::sqrt2 * double{std::abs(scene.x(x))};
        CAPTURE(x, y, distance);
        CHECK((!inside || double{texel[0]} >= segment(distance / 0.4) - 0.02));
        CHECK((!inside || double{texel[0]} <= (distance < 0.8 ? segment(distance / 0.8) + 0.02 : 1e-3)));
    });
}

TEST_CASE("Sun shadows cover the floor behind a raised block at maximum steps and samples", "[gpu]") {
    constexpr std::array color{0.25F, 0.5F, 0.75F, 1.0F};
    const Scene scene;
    const viewport_shadow settings{
        .camera = scene.camera(),
        .contact = {.bias = 0.02F, .thickness = 0.45F, .growth = 1, .steps = 128},
        .sun = {.x = diagonal, .y = 0, .z = diagonal},
        .sun_cosine = 0.99998917F,
        .up = {.x = 0, .y = 0, .z = 1},
        .reach = 4,
        .lift = 0.02F,
        .strength = 1,
        .samples = 16
    };
    const auto place = scene.placed([](float x, float) static { return x < 0 ? -10.0F : -9.0F; });
    const auto normals = scene.even(viewport_surface_role_normals, {0, 0, 1, 0});
    const auto lit = scene.even(viewport_shadow_role_scene, color);
    scene.each_pixel(
        scene.stage.picture(viewport_shadow_plan, settings, viewport_shadow_role_picture, {place, normals, lit}), [&](std::uint32_t x, std::uint32_t y, const std::array<float, 4>& texel) {
            const float distance = -scene.x(x);
            const bool shaded = distance > 0 && distance < 1;
            const bool penumbra = std::abs(distance - 0.8F) <= 0.2F;
            CAPTURE(x, y, distance);
            CHECK_THAT(texel[3], Catch::Matchers::WithinAbs(double{color[3]}, 0));
            std::ranges::for_each(std::views::indices(3UZ), [&](std::size_t channel) {
                const auto whole = double{color[channel]};
                CAPTURE(channel);
                CHECK_THAT(texel[channel], Catch::Matchers::WithinAbs(penumbra ? whole / 2 : shaded ? 0 : whole, (penumbra ? 0.5 : 0.02) * whole));
            });
        });
}

TEST_CASE("A shadow grows in and dies out over the shares of depth its caller states", "[gpu]") {
    const auto [grown, gone, share] = GENERATE(table<float, float, double>({{1.0F, 0.0F, 0.5}, {0.0F, 1.0F, 0.5}, {0.25F, 0.25F, 1.0}}));
    CAPTURE(grown, gone);
    const Scene scene;
    const viewport_shadow settings{
        .camera = scene.camera(),
        .contact = {.thickness = 2, .growth = 1, .soft = {grown, gone}, .steps = 128},
        .sun = {.x = 1, .y = 0, .z = 1e-4F},
        .sun_cosine = 1,
        .reach = 4,
        .strength = 1,
        .samples = 1
    };
    const auto place = scene.placed([](float x, float) static { return x < 0 ? -10.0F : -9.0F; });
    const auto normals = scene.even(viewport_surface_role_normals, {0, 0, 1, 0});
    scene.each_pixel(scene.stage.picture(viewport_shadow_plan, settings, viewport_shadow_role_picture, {place, normals}), [&](std::uint32_t x, std::uint32_t y, const std::array<float, 4>& texel) {
        CAPTURE(x, y);
        CHECK_THAT(texel[0], Catch::Matchers::WithinAbs(scene.x(x) < 0 ? share : 0.0, 1e-3));
    });
}

TEST_CASE("A slanted mirror shows the block its rays meet, and its surroundings where they pass over it", "[gpu]") {
    constexpr float reflectance = 0.04F;
    const Scene scene;
    const viewport_reflection settings{
        .camera = scene.camera(),
        .plane = {.origin = {}, .across = {.x = 1, .y = 0, .z = 0}, .up = {.x = 0, .y = 1, .z = 0}},
        .environment = {0, 0, 1, 1},
        .reach = 10,
        .thickness = 2,
        .steps = 128,
        .reflectance = reflectance,
        .tolerance = std::numeric_limits<float>::infinity(),
        .lift = 0.001F,
        .distance_fade = 1
    };
    const auto place = scene.placed([](float x, float) static { return x < -0.8F ? -9.0F : x < 0 ? -20.0F : x - 10; });
    const auto normals = scene.plane(viewport_surface_role_normals, [](float x, float) static { return x < 0 ? std::array{0.0F, 0.0F, 1.0F, 0.0F} : std::array{-diagonal, 0.0F, diagonal, 0.0F}; });
    const auto lit = scene.even(viewport_reflection_role_scene, {1, 0.5F, 0, 1});
    const double share = double{reflectance} + ((1 - double{reflectance}) * std::pow(1 - double{diagonal}, 5));
    scene.each_pixel(
        scene.stage.picture(viewport_reflection_plan, settings, viewport_reflection_role_picture, {place, normals, lit}), [&](std::uint32_t x, std::uint32_t y, const std::array<float, 4>& texel) {
            const float at = scene.x(x);
            const bool met = at > 0.1F && at < 0.9F;
            const bool passed = at > 1.1F;
            CAPTURE(x, y, at);
            CHECK((!met || (std::abs(double{texel[0]} - share) < 1e-3 && test::Tolerance{}(texel[2], 0.0F))));
            CHECK((!passed || (std::abs(double{texel[2]} - share) < 1e-3 && test::Tolerance{}(texel[0], 0.0F))));
        });
}

}
