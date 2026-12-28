#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <numbers>
#include <vector>

#include "graphics/effects/particles/splats.h"
#include "graphics/effects/particles/sprites.h"
#include "metal/operation.hpp"

namespace {

using Catch::Matchers::WithinAbs;
using Catch::Matchers::WithinRel;
using test::metal::Operation_stage;

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr auto side = 64U;
constexpr auto distance = 4.0F;
constexpr auto pixels = static_cast<float>(side) / distance;
constexpr shading_camera_view view{
    .camera = {
        .view_to_world = {{{1.0F, 0.0F, 0.0F, 0.0F}, {0.0F, 1.0F, 0.0F, 0.0F}, {0.0F, 0.0F, 1.0F, 0.0F}, {0.0F, 0.0F, distance, 1.0F}}},
        .lens = {.kind = shading_camera_projection_rectilinear, .width = side, .height = side, .size = {1.0F, 1.0F}}
    }
};

auto light_of(effect_splat splat, const std::vector<std::array<_Float16, 3>>& harmonics, effect_splats drawing, float support = 3.0F) -> double {
    const Operation_stage stage{side, side};
    drawing.capacity = 1U;
    drawing.view = view;
    const auto sprites = stage.items<effect_sprite>(
        effect_splat_sprites_plan, drawing, effect_splats_role_sprites, 1U, {{effect_splats_role_splats, stage.buffer(std::array{splat})}, {effect_splats_role_harmonics, stage.buffer(harmonics)}});
    auto painting = effect_sprites_standard;
    painting.capacity = 1U;
    painting.support = support;
    painting.view = view;
    const auto picture = stage.picture(effect_sprites_plan, painting, effect_sprites_role_picture, {{effect_sprites_role_sprites, stage.buffer(sprites)}});
    return std::ranges::fold_left(picture, 0.0, [](double sum, const auto& pixel) static { return sum + static_cast<double>(pixel[0]); });
}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("a splat gives the light of its bell, however thin it is and wherever the bell ends", "[native][gpu][particles]") {
    @autoreleasepool {
        constexpr auto opacity = 0.5F;
        constexpr auto wide = 0.25F;
        const auto thin = GENERATE(0.25F, 0.02F, 0.002F);
        const auto support = GENERATE(3.0F, 5.0F);
        CAPTURE(thin, support);
        auto drawing = effect_splats_whole;
        drawing.degree = 0U;
        const effect_splat splat{.center = {0.0F, 0.0F, 0.0F}, .opacity = opacity, .axes = {{wide, 0.0F, 0.0F}, {0.0F, thin, 0.0F}, {0.0F, 0.0F, wide}}};
        const auto expected = 0.5 * opacity * 2.0 * std::numbers::pi * wide * pixels * thin * pixels;
        CHECK_THAT(light_of(splat, {{0.0F16, 0.0F16, 0.0F16}}, drawing, support), WithinRel(expected, 0.03));
    }
}

TEST_CASE("a splat takes its color from the side it is seen from, and none is drawn outside the box", "[native][gpu][particles]") {
    @autoreleasepool {
        const effect_splat splat{.center = {0.0F, 0.0F, 0.0F}, .opacity = 0.5F, .axes = {{0.25F, 0.0F, 0.0F}, {0.0F, 0.25F, 0.0F}, {0.0F, 0.0F, 0.25F}}};
        const std::vector<std::array<_Float16, 3>> harmonics{{0.0F16, 0.0F16, 0.0F16}, {0.0F16, 0.0F16, 0.0F16}, {0.5F16, 0.5F16, 0.5F16}, {0.0F16, 0.0F16, 0.0F16}};
        auto drawing = effect_splats_whole;
        drawing.degree = 0U;
        const auto even = light_of(splat, harmonics, drawing);
        drawing.degree = 1U;
        const auto turned = light_of(splat, harmonics, drawing);
        drawing.upper = {INFINITY, INFINITY, -0.1F};
        REQUIRE(even > 0.0);
        CHECK_THAT(turned / even, WithinAbs((0.5 - 0.5 * std::sqrt(0.75 / std::numbers::pi)) / 0.5, 0.01));
        CHECK(light_of(splat, harmonics, drawing) == 0.0);
        drawing.upper = effect_splats_whole.upper;
        drawing.cut.count = 2U;
        drawing.cut.planes[0] = {.origin = {-1.0F, 0.0F, 0.0F}, .across = {0.0F, 1.0F, 0.0F}, .up = {0.0F, 0.0F, 1.0F}};
        drawing.cut.planes[1] = {.origin = {1.0F, 0.0F, 0.0F}, .across = {0.0F, 1.0F, 0.0F}, .up = {0.0F, 0.0F, 1.0F}};
        CHECK(light_of(splat, harmonics, drawing) == 0.0);
        drawing.cut.notched = 1U;
        CHECK_THAT(light_of(splat, harmonics, drawing), WithinRel(turned, 1e-6));
    }
}

}
