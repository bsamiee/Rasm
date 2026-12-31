#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <initializer_list>
#include <numbers>
#include <ranges>

#import <Metal/Metal.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include "graphics/effects/water/surface.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/light/sources.h"
#include "metal/bindings.hxx"
#include "metal/buffer.hxx"
#include "metal/operation.hxx"
#include "metal/refusals.hxx"

namespace effects {

namespace {

using Catch::Matchers::WithinRel;
using test::metal::Operation_stage;

// --- [VALUES] --------------------------------------------------------------------------

constexpr shading_camera_view straight_down{
    .camera =
        {.view_to_world = {.rows = {{1.0F, 0.0F, 0.0F, 0.0F}, {0.0F, 0.0F, -1.0F, 0.0F}, {0.0F, 1.0F, 0.0F, 0.0F}, {0.0F, 10.0F, 0.0F, 1.0F}}},
            .lens = {.kind = shading_camera_projection_rectilinear, .width = 1U, .height = 1U, .size = {0.001F, 0.001F}}},
    .depth = {.scale = 1.0F, .empty = -1.0F}
};

constexpr effect_water_scene black_water{
    .look = {.absorption = {.x = 1.0F, .y = 1.0F, .z = 1.0F}, .ior = 1.333F, .depth = 100.0F, .breaking = {1.0F, 2.0F}},
    .view = straight_down,
    .surroundings = {.turn = {0.0F, 0.0F, 0.0F, 1.0F}, .gain = {.x = 1.0F, .y = 1.0F, .z = 1.0F}},
    .steps = 24U,
    .samples = 4U
};

// --- [FIXTURES] ------------------------------------------------------------------------

auto light(const Operation_stage& stage, const effect_water_scene& scene, std::initializer_list<test::metal::Supplied> supplied) -> double {
    return double{stage.picture(effect_water_plan, scene, effect_water_role_picture, supplied).front()[1]};
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Rough water mirrors as wide a part of the whole picture without smaller levels as with them", "[native][gpu][water]") {
    test::metal::with_stage(1U, 1U, [](const Operation_stage& stage) static {
        auto scene = black_water;
        scene.look.roughness = 0.3F;
        scene.whole = straight_down;
        scene.whole.camera.lens = {.kind = shading_camera_projection_rectilinear, .width = 64U, .height = 64U, .size = {1.0F, 1.0F}};
        const auto black = stage.solid({.width = 16U, .height = 16U}, {0, 0, 0, 1});
        const auto shown = [&](bool mipmapped) {
            constexpr auto dark = 36U;
            const auto& lens = scene.whole.camera.lens;
            const auto whole = stage.target({.width = lens.width, .height = lens.height}, MTLPixelFormatRGBA32Float, mipmapped);
            std::ranges::for_each(std::views::indices(whole.mipmapLevelCount), [&](NSUInteger level) {
                const auto span = 1U << level;
                const auto texels = test::metal::sampled(lens.width / span, lens.height / span, [&](std::uint32_t column, std::uint32_t) {
                    const auto end = (column + 1U) * span;
                    const auto lit = 100.0F * static_cast<float>(end - std::clamp(dark, end - span, end)) / static_cast<float>(span);
                    return std::array{lit, lit, lit, 1.0F};
                });
                test::metal::write_texels(whole, texels, level);
            });
            return light(stage, scene, {{.role = effect_water_role_scene, .object = black}, {.role = effect_water_role_whole, .object = whole}});
        };
        const auto leveled = shown(true);
        REQUIRE(leveled > 0.1);
        CHECK_THAT(shown(false), WithinRel(leveled, 0.25));
    });
}

TEST_CASE("Ripples too small to draw spread the sun as Cox and Munk measured", "[native][gpu][water]") {
    constexpr auto variance = 0.02;
    constexpr auto radius = 0.00465F;
    test::metal::with_stage(1U, 1U, [](const Operation_stage& stage) static {
        constexpr auto facing = 0.333 * 0.333 / (2.333 * 2.333);
        auto scene = black_water;
        scene.bands.finer = {.x = static_cast<float>(variance), .y = static_cast<float>(variance), .z = 0.0F};
        const auto radiance = static_cast<float>(1.0 / (std::numbers::pi * std::pow(std::sin(double{radius}), 2.0)));
        const shading_light sun{.shape = shading_light_shape_distant, .center = {.x = 0.0F, .y = 1.0F, .z = 0.0F}, .angular_radius = radius, .radiance = {.x = radiance, .y = radiance, .z = radiance}};
        scene.lamps = &sun;
        scene.lamp_count = 1U;
        CHECK_THAT(light(stage, scene, {{.role = effect_water_role_surroundings, .object = stage.solid({.width = 16U, .height = 16U}, {0, 0, 0, 1})}}),
            WithinRel(facing / (8.0 * std::numbers::pi * variance), 0.1));
    });
}

TEST_CASE("Water refuses lamps that were not handed over by their count", "[native][water]") {
    auto scene = black_water;
    scene.lamp_count = 1U;
    test::metal::refuses(effect_water_plan, scene, "lamp_count");
}

}
