#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <initializer_list>
#include <numbers>
#include <ranges>
#include <span>
#include <vector>

#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>
#include <simd/simd.h>

#include "graphics/viewport/plans.h"
#include "graphics/viewport/view.h"
#include "graphics/viewport/visibility.h"
#include "metal/bindings.hxx"
#include "testing/tolerance.hxx"

#include "scene.hxx"

namespace graphics::viewport {

namespace {

using Catch::Matchers::WithinAbs;

// --- [VALUES] --------------------------------------------------------------------------

constexpr float diagonal = std::numbers::sqrt2_v<float> / 2;
constexpr float occlusion_radius = 0.8F;

// --- [FIXTURES] ------------------------------------------------------------------------

struct Visibility : Scene {
    auto occluded(std::initializer_list<test::metal::Supplied> supplied) const -> std::vector<std::array<float, 4>> {
        const viewport_occlusion occlusion{
            .camera = camera(),
            .occlusion = {.radius = occlusion_radius, .thickness = occlusion_radius, .power = 1, .slices = 16, .steps = 32, .seed = 7},
            .filter = {.smoothing = 0.2F, .normal_power = 8, .stride = 1, .pixel = 1}
        };
        return picture(viewport_occlusion_plan, occlusion, viewport_occlusion_role_shares, supplied);
    }

    auto shadowed(viewport_shadow settings, const auto&... supplied) const -> std::vector<std::array<float, 4>> {
        settings.camera = camera();
        settings.contact.growth = 1;
        settings.contact.steps = 128;
        settings.reach = 4;
        settings.strength = 1;
        const auto place = placed([](float across, float) static { return across < 0 ? -10.0F : -9.0F; });
        const auto normals = even(viewport_surface_role_normals, {0, 0, 1, 0});
        return picture(viewport_shadow_plan, settings, viewport_shadow_role_picture, {place, normals, supplied...});
    }
};

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(Visibility, "Face-on and grazing planes stay unoccluded with stored or derived normals, from positions or depth", "[gpu]") {
    const auto slope = GENERATE(0.0F, 3.7320508F);
    const auto stored = GENERATE(false, true);
    const auto from_depth = GENERATE(false, true);
    CAPTURE(slope, stored, from_depth);
    const auto normal = unit_normal(simd_float3{0, -slope, 1});
    const auto height = [slope](float, float up) { return (slope * up) - 10; };
    const auto place = from_depth ? plane(viewport_surface_role_depths, [&](float across, float up) { return std::array{-height(across, up), 0.0F, 0.0F, 1.0F}; }) : placed(height);
    const auto shares = stored ? occluded({place, even(viewport_surface_role_normals, normal)}) : occluded({place});
    each_pixel(
        [&](float, float, const std::array<float, 4>& texel) {
            CHECK(texel[0] >= 0.0F);
            CHECK(texel[0] <= 1e-3F);
            CHECK_THAT(std::span{texel}.last(3UZ), Catch::Matchers::RangeEquals(std::span{normal}.first(3UZ), test::Tolerance{.absolute = 1e-4}));
        },
        shares);
}

TEST_CASE_METHOD(Visibility, "Inside corners darken toward a right-angle crease and clear beyond the occlusion radius", "[gpu]") {
    const auto fold = placed([](float across, float) static { return std::abs(across) - 10; });
    const auto normals = plane(viewport_surface_role_normals, [](float across, float) static { return unit_normal(simd_float3{std::copysign(1.0F, -across), 0, 1}); });
    const auto segment = [](double cosine) static {
        const double bounded = std::min(cosine, 1.0);
        return (std::acos(bounded) - (bounded * std::sqrt(1 - (bounded * bounded)))) / std::numbers::pi;
    };
    each_pixel(
        [&](float across, float up, const auto& texel) {
            const bool inside = std::abs(up) < 0.5F * occlusion_radius;
            const double distance = std::numbers::sqrt2 * double{std::abs(across)};
            CAPTURE(distance);
            CHECK((!inside || double{texel[0]} >= segment(distance / (0.5 * double{occlusion_radius})) - 0.02));
            CHECK((!inside || double{texel[0]} <= (distance < double{occlusion_radius} ? segment(distance / double{occlusion_radius}) + 0.02 : 1e-3)));
        },
        occluded({fold, normals}));
}

TEST_CASE_METHOD(Visibility, "Sun shadows cover the floor behind a raised block at maximum steps and samples", "[gpu]") {
    constexpr std::array color{0.25F, 0.5F, 0.75F, 1.0F};
    const viewport_shadow settings{.contact = {.bias = 0.02F, .thickness = 0.45F}, .sun = {.x = diagonal, .z = diagonal}, .sun_cosine = 0.99998917F, .up = {.z = 1}, .lift = 0.02F, .samples = 16};
    each_pixel(
        [color](float across, float, const auto& texel) {
            const float distance = -across;
            const bool shaded = distance > 0 && distance < 1;
            const bool penumbra = std::abs(distance - 0.8F) <= 0.2F;
            CAPTURE(distance);
            CHECK_THAT(texel[3], WithinAbs(double{color[3]}, 0));
            std::ranges::for_each(std::views::indices(3UZ), [&](std::size_t channel) {
                const auto whole = double{color[channel]};
                CAPTURE(channel);
                CHECK_THAT(texel[channel], WithinAbs(penumbra ? whole / 2 : shaded ? 0 : whole, (penumbra ? 0.5 : 0.02) * whole));
            });
        },
        shadowed(settings, even(viewport_shadow_role_scene, color)));
}

TEST_CASE_METHOD(Visibility, "A shadow grows in and dies out over the shares of depth its caller states", "[gpu]") {
    const auto [grown, gone, share] = GENERATE(table<float, float, double>({{1.0F, 0.0F, 0.5}, {0.0F, 1.0F, 0.5}, {0.25F, 0.25F, 1.0}}));
    CAPTURE(grown, gone);
    const viewport_shadow settings{.contact = {.thickness = 2, .soft = {grown, gone}}, .sun = {.x = 1, .z = 1e-4F}, .sun_cosine = 1, .samples = 1};
    each_pixel([share](float across, float, const auto& texel) { CHECK_THAT(texel[0], WithinAbs(across < 0 ? share : 0.0, 1e-3)); }, shadowed(settings));
}

TEST_CASE_METHOD(Visibility, "A slanted mirror shows the block its rays meet, and its surroundings where they pass over it", "[gpu]") {
    constexpr float reflectance = 0.04F;
    const viewport_reflection settings{
        .camera = camera(),
        .plane = facing_plane(),
        .environment = {0, 0, 1, 1},
        .reach = 10,
        .thickness = 2,
        .steps = 128,
        .reflectance = reflectance,
        .tolerance = endless,
        .lift = 0.001F,
        .distance_fade = 1
    };
    const auto place = placed([](float across, float) static { return across < -0.8F ? -9.0F : across < 0 ? -20.0F : across - 10; });
    const auto normals = plane(viewport_surface_role_normals, [](float across, float) static { return unit_normal(simd_float3{across < 0 ? 0.0F : -1.0F, 0, 1}); });
    const double share = double{reflectance} + ((1 - double{reflectance}) * std::pow(1 - double{diagonal}, 5));
    const auto mirror = picture(viewport_reflection_plan, settings, viewport_reflection_role_picture, {place, normals, even(viewport_reflection_role_scene, {1, 0.5F, 0, 1})});
    each_pixel(
        [share](float across, float, const auto& texel) {
            const bool met = across > 0.1F && across < 0.9F;
            const bool passed = across > 1.1F;
            CAPTURE(across);
            CHECK((!met || (std::abs(double{texel[0]} - share) < 1e-3 && test::Tolerance{}(texel[2], 0.0F))));
            CHECK((!passed || (std::abs(double{texel[2]} - share) < 1e-3 && test::Tolerance{}(texel[0], 0.0F))));
        },
        mirror);
}

}
