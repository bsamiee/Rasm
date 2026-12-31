#include <algorithm>
#include <cmath>
#include <cstdint>
#include <functional>
#include <initializer_list>
#include <limits>
#include <ranges>

#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include "graphics/effects/water/precipitation.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/weather.h"
#include "metal/bindings.hxx"
#include "metal/operation.hxx"
#include "metal/refusals.hxx"

namespace effects {

namespace {

using Catch::Matchers::WithinRel;

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::uint32_t side = 128;

// --- [FIXTURES] ------------------------------------------------------------------------

auto rain_seen(float turn, float rise) -> effect_precipitation_scene {
    const float across = std::cos(turn);
    const float along = std::sin(turn);
    const float level = std::cos(rise);
    const float upward = std::sin(rise);
    return {
        .time = 100'000.25,
        .storm =
            {.spells = {{.wind = {.velocity = {.x = 4, .y = 0, .z = 2}, .roughness = 0.03F, .gust_length = 20, .gust_life = 10, .seed = 1}, .fall = {.rate = 25, .temperature = 270, .seed = 3}}},
                .count = 1},
        .look =
            {.streak = {.longest = 10000, .tail_width = 1, .tail_opacity = 1, .head_opacity = 1, .falloff = 1},
                .count = 4,
                .width = 1,
                .pace = 1,
                .tint = {.x = 1, .y = 1, .z = 1},
                .nearest = 1,
                .farthest = 41,
                .focus = 10,
                .sheets = 3},
        .view = {
            .camera =
                {.view_to_world = {.rows = {{across, 0, -along, 0}, {-upward * along, level, -upward * across, 0}, {level * along, -upward, level * across, 0}, {30, 50, -20, 1}}},
                    .lens = {.kind = shading_camera_projection_rectilinear, .width = side, .height = side, .size = {0.4F, 0.4F}}},
            .depth = {.scale = 1, .empty = std::numeric_limits<float>::infinity()}
        }
    };
}

auto mean_cover(const effect_precipitation_scene& scene, const test::metal::Operation_stage& stage, std::initializer_list<test::metal::Supplied> supplied = {}) -> double {
    const auto pixels = stage.picture(effect_precipitation_plan, scene, effect_precipitation_role_picture, supplied);
    return std::ranges::fold_left(pixels | std::views::elements<3>, 0.0, std::plus{}) / static_cast<double>(pixels.size());
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Rain hides the share of a flat view its drops cross", "[gpu][precipitation]") {
    test::metal::with_stage(side, side, [](const test::metal::Operation_stage& stage) static {
        auto scene = rain_seen(0.2F, 0.1F);
        scene.view.camera.lens.kind = shading_camera_projection_orthographic;
        scene.view.camera.lens.size = {4.0F, 4.0F};
        const double section = 0.5 * double{shading_weather_extinction(scene.storm.spells[0].fall)};
        const double reach = double{scene.look.farthest} - double{scene.look.nearest};
        CHECK_THAT(mean_cover(scene, stage), WithinRel(1.0 - std::exp(-section * double{scene.look.count} * reach), 0.08));
    });
}

TEST_CASE("The drops Marshall and Palmer counted in a shower of 8 mm an hour leave 0.51 of the contrast of a hill 500 m away", "[gpu][precipitation]") {
    test::metal::with_stage(side, side, [](const test::metal::Operation_stage& stage) static {
        auto scene = rain_seen(0, 0);
        scene.storm.spells[0].fall.rate = 8;
        scene.look.count = 1;
        scene.look.farthest = 2;
        const auto hill = stage.solid({500, 0, 0, 1});
        CHECK_THAT(1.0 - mean_cover(scene, stage, {{.role = effect_precipitation_role_depth, .object = hill}}), WithinRel(0.51, 0.03));
    });
}

TEST_CASE("Lamps that were not handed over are refused by their count", "[native][precipitation]") {
    auto scene = rain_seen(0, 0);
    scene.lamp_count = 1U;
    test::metal::refuses(effect_precipitation_plan, scene, "lamp_count");
}

}
