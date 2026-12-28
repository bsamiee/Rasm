#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <numbers>

#include "graphics/effects/particles/splats.h"
#include "graphics/effects/particles/sprites.h"
#include "graphics/shading/camera.h"
#include "metal/operation.hpp"

namespace {

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr auto side = 64U;
constexpr shading_camera_view view{
    .camera = {
        .view_to_world = {{{1.0F, 0.0F, 0.0F, 0.0F}, {0.0F, 1.0F, 0.0F, 0.0F}, {0.0F, 0.0F, 1.0F, 0.0F}, {0.0F, 0.0F, 4.0F, 1.0F}}},
        .lens = {.kind = shading_camera_projection_rectilinear, .width = side, .height = side, .size = {1.0F, 1.0F}}
    }
};

auto light_of(std::uint32_t degree) -> double {
    constexpr effect_splat splat{
        .center = {.x = 0.0F, .y = 0.0F, .z = 0.0F}, .opacity = 0.5F, .axes = {{.x = 0.25F, .y = 0.0F, .z = 0.0F}, {.x = 0.0F, .y = 0.25F, .z = 0.0F}, {.x = 0.0F, .y = 0.0F, .z = 0.25F}}
    };
    constexpr std::array<std::array<_Float16, 3>, 4> harmonics{{{0.0F16, 0.0F16, 0.0F16}, {0.0F16, 0.0F16, 0.0F16}, {0.5F16, 0.5F16, 0.5F16}, {0.0F16, 0.0F16, 0.0F16}}};
    const test::metal::Operation_stage stage{side, side};
    auto drawing = effect_splats_whole;
    drawing.capacity = 1U;
    drawing.view = view;
    drawing.degree = degree;
    const auto sprites = stage.items<effect_sprite>(effect_splat_sprites_plan,
        drawing,
        effect_splats_role_sprites,
        1U,
        {{.role = effect_splats_role_splats, .object = stage.buffer(std::array{splat})}, {.role = effect_splats_role_harmonics, .object = stage.buffer(harmonics)}});
    auto painting = effect_sprites_standard;
    painting.capacity = 1U;
    painting.support = 3.0F;
    painting.view = view;
    const auto picture = stage.picture(effect_sprites_plan, painting, effect_sprites_role_picture, {{.role = effect_sprites_role_sprites, .object = stage.buffer(sprites)}});
    return std::ranges::fold_left(picture, 0.0, [](double sum, const auto& pixel) static { return sum + static_cast<double>(pixel[0]); });
}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("a splat takes its color from the side it is seen from, by the harmonics splats are stored in", "[native][gpu][particles]") {
    @autoreleasepool {
        const auto even = light_of(0U);
        REQUIRE(even > 0.0);
        CHECK_THAT(light_of(1U) / even, Catch::Matchers::WithinAbs((0.5 - 0.5 * std::sqrt(0.75 / std::numbers::pi)) / 0.5, 0.01));
    }
}

}
